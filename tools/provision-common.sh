#!/usr/bin/env bash
# Common helpers for provisioning scripts
# Do NOT set -euo pipefail here because this file is sourced by other scripts
# and we don't want to alter their shell options unexpectedly.
# The exception: an inherited SHELLOPTS=allexport would put every secret into child environments.
set +a

# Compute repo root relative to the caller script that sourced this file.
# Usage: provision::repo_root
provision::repo_root() {
  # BASH_SOURCE[0] is this file; BASH_SOURCE[1] is the immediate caller
  local caller_dir
  caller_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[1]}")" &>/dev/null && pwd)
  cd -- "${caller_dir}/.." >/dev/null 2>&1 && pwd
}

# Simple log helpers (kept quiet: no colors, no set -e)
provision::info() { echo "[info] $*" >&2; }
provision::warn() { echo "[warn] $*" >&2; }
provision::error() { echo "[error] $*" >&2; }

# Validate required tools are installed
# Usage: provision::require_tools
# This should be called early in provisioning scripts to ensure yq and jq are available
provision::require_tools() {
  local missing=()
  
  if ! command -v yq >/dev/null 2>&1; then
    missing+=("yq")
  fi
  
  if ! command -v jq >/dev/null 2>&1; then
    missing+=("jq")
  fi
  
  if [[ ${#missing[@]} -gt 0 ]]; then
    provision::error "Required tools not found: ${missing[*]}"
    provision::error ""
    provision::error "Please install the missing tools:"
    for tool in "${missing[@]}"; do
      case "$tool" in
        yq)
          provision::error "  yq: https://github.com/mikefarah/yq#install"
          provision::error "      brew install yq  (macOS)"
          provision::error "      or: go install github.com/mikefarah/yq/v4@latest"
          ;;
        jq)
          provision::error "  jq: https://stedolan.github.io/jq/download/"
          provision::error "      brew install jq  (macOS)"
          provision::error "      apt-get install jq  (Ubuntu/Debian)"
          ;;
      esac
    done
    return 1
  fi
  
  return 0
}

# Parse YAML value from file using yq
# Usage: provision::yaml_get <file> <key>
# Example: provision::yaml_get /path/to/file.yaml .stringData.githubOrg
# For multi-line values like private keys: provision::yaml_get file.yaml .stringData.githubAppPrivateKey
provision::yaml_get() {
  local file="$1" key="$2"
  if [[ ! -f "$file" ]]; then
    return 1
  fi
  # yq prints the literal string "null" for a missing key; callers test with -n, so map it to "".
  yq eval "$key // \"\"" "$file" 2>/dev/null || true
}

# Parse JSON value using jq
# Usage: provision::json_get <json_string> <jq_expression>
# Example: provision::json_get "$response" '.token'
provision::json_get() {
  local json="$1" expr="$2"
  printf '%s' "$json" | jq -r "$expr" 2>/dev/null || true
}

# Determine the default SSH key paths (returns base path without .pub)
# Preference: id_ed25519, fallback: id_rsa
provision::default_ssh_key_base() {
  local ssh_dir pub base
  ssh_dir="${HOME}/.ssh"
  for base in "${ssh_dir}/id_ed25519" "${ssh_dir}/id_rsa"; do
    if [[ -f "${base}" && -f "${base}.pub" ]]; then
      echo "${base}"
      return 0
    fi
  done
  return 1
}

# Print SSH public key fingerprint (if ssh-keygen is available)
provision::ssh_pub_fingerprint() {
  local pub="$1"
  if command -v ssh-keygen >/dev/null 2>&1; then
    ssh-keygen -lf "$pub" 2>/dev/null || true
  else
    echo "$pub (ssh-keygen not found)"
  fi
}

# Determine default SOPS age private key file
provision::default_age_key_file() {
  if [[ -n "${SOPS_AGE_KEY_FILE:-}" ]]; then
    echo "$SOPS_AGE_KEY_FILE"
  else
    echo "${HOME}/.config/sops/age/keys.txt"
  fi
}

# Point SOPS at that key file when the caller named no key of their own.
#
# Bare `sops` finds ~/.config/sops/age/keys.txt by itself on Linux only; on macOS its
# default is ~/Library/Application Support/sops/age/keys.txt. tools/sops/decrypt.sh sets
# SOPS_AGE_KEY_FILE for itself, but a provisioning script that calls `sops -d` directly
# (restoring a Secret from its SOPS copy, merging into one) could not decrypt on a Mac
# whose key sits where this repo's README puts it. Runs when this file is sourced, so
# every such script gets the same default; a caller's own SOPS_AGE_KEY_FILE or
# SOPS_AGE_KEY is left alone. SOPS_AGE_KEY holds the private key itself: `:+set` keeps the
# key out of a `bash -x` trace.
provision::use_default_age_key() {
  local default="${HOME:-}/.config/sops/age/keys.txt"
  if [[ -z "${SOPS_AGE_KEY_FILE:-}" && -z "${SOPS_AGE_KEY:+set}" && -f "$default" ]]; then
    export SOPS_AGE_KEY_FILE="$default"
  fi
}
provision::use_default_age_key

# Print age public recipients derived from a keys.txt (non-sensitive)
# If multiple private keys are present, prints all corresponding recipients.
provision::age_list_public_recipients() { provision::without_xtrace provision::_age_list_public_recipients "$@"; }
provision::_age_list_public_recipients() {
  local keyfile="$1"
  if ! command -v age-keygen >/dev/null 2>&1; then
    echo "age-keygen not found"
    return 0
  fi
  if [[ ! -f "$keyfile" ]]; then
    echo "(no key file)"
    return 0
  fi
  # Extract each AGE-SECRET-KEY line and derive its public key
  local line tmp pub
  while IFS= read -r line; do
    [[ "$line" == AGE-SECRET-KEY-* ]] || continue
    tmp=$(mktemp) || { echo "(tmpfile error)"; continue; }
    printf '%s\n' "$line" > "$tmp"
    pub=$(age-keygen -y "$tmp" 2>/dev/null || true)
    rm -f "$tmp"
    [[ -n "$pub" ]] && echo "$pub"
  done < "$keyfile"
}

# Validate local default SSH and SOPS keys; print non-sensitive info
# Returns 0 if both are present, 1 otherwise.
provision::validate_local_keys() {
  local ok=0

  # SSH
  local ssh_base ssh_pub
  if ssh_base=$(provision::default_ssh_key_base); then
    ssh_pub="${ssh_base}.pub"
    provision::info "Found SSH public key: ${ssh_pub}"
    provision::info "SSH fingerprint: $(provision::ssh_pub_fingerprint "$ssh_pub")"
  else
    provision::warn "Default SSH key not found (~/.ssh/id_ed25519 or id_rsa)."
    ok=1
  fi

  # SOPS/age
  local age_file
  age_file=$(provision::default_age_key_file)
  if [[ -f "$age_file" ]]; then
    provision::info "Found SOPS age key file: ${age_file}"
    provision::info "Age public recipients:"
    provision::age_list_public_recipients "$age_file"
  else
    provision::warn "SOPS age key file not found: ${age_file}"
    provision::warn "Set SOPS_AGE_KEY_FILE or create ${HOME}/.config/sops/age/keys.txt"
    ok=1
  fi

  return $ok
}

# Compute envs/ directory path.
# Resolution order:
#   1. INFRA_ENVS_ROOT env var (explicit override)
#   2. Sibling checkout: ../infra-envs/envs (split-repo layout)
#   3. Legacy: envs/ inside the same repo (monorepo layout)
# Usage: provision::envs_root
provision::envs_root() {
  if [[ -n "${INFRA_ENVS_ROOT:-}" ]]; then
    echo "${INFRA_ENVS_ROOT}"
    return
  fi
  local rr
  rr=$(provision::repo_root)
  # New layout: infra-envs checked out as sibling
  if [[ -d "${rr}/../infra-envs/envs" ]]; then
    echo "$(cd "${rr}/../infra-envs/envs" && pwd)"
    return
  fi
  # Legacy: envs/ inside same repo
  echo "${rr}/envs"
}

# Refuse to write plaintext credentials anywhere git would carry them.
#
# Two questions, not one. `git check-ignore` reports nothing for a path that is
# already TRACKED, so a secret committed once keeps passing an ignore check for
# ever -- the ignore rule is consulted only for untracked paths. Ask both: is it
# ignored, and is it already in the index.
#
# Outside a git work tree there is nothing to leak into, so that is a pass. A
# non-existent target is fine too: we walk up to the nearest directory that does
# exist, because the caller is about to create the rest.
#
# Usage: provision::assert_plaintext_ignored PATH [IGNORE_RULE]   (returns non-zero to refuse)
#   IGNORE_RULE is the .gitignore line suggested when PATH is not ignored
#   (default: **/secrets.plain/).
provision::assert_plaintext_ignored() {
  local target="$1" rule="${2:-**/secrets.plain/}" base repo rel
  base="$target"
  while [[ ! -d "$base" && "$base" != "/" && "$base" != "." ]]; do
    base="$(dirname "$base")"
  done
  repo=$(git -C "$base" rev-parse --show-toplevel 2>/dev/null) || return 0
  rel="${target#"${repo}"/}"

  if git -C "$repo" ls-files --error-unmatch -- "$rel" >/dev/null 2>&1; then
    provision::error "Refusing to write plaintext credentials: '${rel}' is already tracked by git."
    provision::error "It is in the history of ${repo} and an ignore rule will not retract it."
    provision::error "Take it out of the index, rotate whatever it held, then retry:"
    provision::error "    git -C ${repo} rm --cached -r -- '${rel}'"
    return 1
  fi

  if ! git -C "$repo" check-ignore -q -- "$target" 2>/dev/null; then
    provision::error "Refusing to write plaintext credentials: '${rel}' is not git-ignored in ${repo}."
    provision::error "Add the rule before anything is written there:"
    provision::error "    echo '${rule}' >> ${repo}/.gitignore"
    return 1
  fi
  return 0
}

# Echo the path of an environment's admin kubeconfig, restoring it from its encrypted copy
# (envs/<env>/secrets.sops/kubeconfig) when the git-ignored plaintext is missing, e.g. in a
# fresh clone of the envs repo. See tools/sops/kubeconfig.sh.
# Usage: KUBECONFIG="$(provision::ensure_kubeconfig <env>)" || exit 1
provision::ensure_kubeconfig() {
  local env_name="$1" file
  file="$(provision::envs_root)/${env_name}/kubeconfig.yaml"
  if [[ ! -f "$file" ]]; then
    "$(provision::repo_root)/tools/sops/kubeconfig.sh" restore "$env_name" >&2 || {
      provision::error "Kubeconfig not found: ${file}"
      return 1
    }
  fi
  echo "$file"
}

# Resolve a Helm chart directory, allowing an envs-repo override.
# Usage: provision::chart_path NAME  -> echoes the chart directory
# Precedence: envs/shared/apps/<NAME> (per-installation customization override)
# over the chart bundled with infra-skills at charts/<NAME>.
provision::chart_path() {
  local name=$1
  local override
  override="$(provision::envs_root)/shared/apps/${name}"
  if [[ -d "$override" ]]; then
    echo "$override"
    return 0
  fi
  # infra-skills root relative to this file (tools/provision-common.sh)
  local tools_root
  tools_root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." &>/dev/null && pwd)
  local bundled="${tools_root}/charts/${name}"
  if [[ -d "$bundled" ]]; then
    echo "$bundled"
    return 0
  fi
  provision::error "Chart '${name}' not found (looked in ${override} and ${bundled})"
  return 1
}

# Optionally load envs/<env>/env.properties if the first argument looks like an env name
# and the file exists. Sets ENV_NAME and sources the file into the caller's environment.
# returns 1 if nothing was loaded and arguments should remain unchanged.
# Usage in caller scripts:
#   # after computing REPO_ROOT if needed
#   source "$REPO_ROOT/tools/provision-common.sh"
#   if provision::load_env "${1:-}"; then shift; fi
provision::load_env() {
  local first_arg=${1:-}
  if [[ -z "$first_arg" ]]; then
    return 1
  fi
  # treat arguments starting with '-' as flags, not env names
  if [[ ${first_arg:0:1} == '-' ]]; then
    return 1
  fi
  local envs_root
  envs_root=$(provision::envs_root)
  local env_file="${envs_root}/${first_arg}/env.properties"
  if [[ -f "$env_file" ]]; then
    ENV_NAME="$first_arg"
    # A node's tailnet tag and its host switches come from its own file only, never from the operator's shell.
    unset TAILSCALE_TAG UFW_ALLOW_MINECRAFT UFW_ALLOW_WG1 K3S_AUDIT_LOG
    # Without a trace: the file can hold credentials (HARBOR_ADMIN_PASSWORD, for example).
    # shellcheck disable=SC1090
    provision::without_xtrace source "$env_file"
    export ENV_NAME
    return 0
  fi
  return 1
}

# --- Entity scopes (INFRA-269, docs/SCOPES.md) ---
# A scope is a named group of worker nodes of one cluster, in one location, labelled and
# tainted so that only the scope's workloads (its own Kafka, Scylla, Pekko apps) run there.
# Config: envs/<env>/scopes/<scope>/scope.properties. Node names: <scope>-<n>, n = 1..NODES.

# The label and taint key every scope node carries; the value is the scope name.
SCOPE_LABEL_KEY="infra-skills/scope"
# Kubelet-proof copy of the label (node-restriction.kubernetes.io/* cannot be set by a node).
SCOPE_RESTRICTED_LABEL_KEY="node-restriction.kubernetes.io/scope"

# provision::scope_name_valid <scope> -> 0 when a DNS-1123 label of at most 20 chars
provision::scope_name_valid() {
  [[ "${1:-}" =~ ^[a-z]([a-z0-9-]{0,18}[a-z0-9])?$ ]]
}

# provision::scope_file <env> <scope> -> path of the scope's scope.properties (may not exist)
provision::scope_file() {
  echo "$(provision::envs_root)/$1/scopes/$2/scope.properties"
}

# provision::load_scope <env> <scope>
# Sources the scope's scope.properties after the env's env.properties is loaded, and sets the
# scope defaults. Exports SCOPE_NAME, SCOPE_NAMESPACE, SCOPE_NODES, SCOPE_TAINT, SCOPE_LABELS.
# Returns 1 (with an error) when the scope name is invalid or its file is missing.
provision::load_scope() {
  local env="$1" scope="$2" file
  if ! provision::scope_name_valid "$scope"; then
    provision::error "invalid scope name '$scope' (lowercase letters, digits, '-'; at most 20 chars)"
    return 1
  fi
  file=$(provision::scope_file "$env" "$scope")
  if [[ ! -f "$file" ]]; then
    provision::error "scope '$scope' of env '$env' not found ($file missing)"
    return 1
  fi
  # shellcheck disable=SC1090
  provision::without_xtrace source "$file"
  SCOPE_NAME="$scope"
  : "${NODES:=3}"
  : "${HCLOUD_LOCATION:=hel1}"
  : "${HCLOUD_IMAGE:=ubuntu-24.04}"
  : "${SCOPE_TAILSCALE_TAG:=tag:scope-${scope}}"
  : "${SCOPE_NAMESPACE:=scope-${scope}}"
  : "${KAFKA_REPLICAS:=3}"
  : "${KAFKA_RF:=3}"
  : "${KAFKA_MIN_ISR:=2}"
  : "${SCYLLA_MEMBERS:=3}"
  : "${SCYLLA_RF:=3}"
  : "${SCOPE_STORAGE_CLASS:=local-path}"
  SCOPE_NODES="$NODES"
  SCOPE_TAINT="${SCOPE_LABEL_KEY}=${scope}:NoSchedule"
  SCOPE_LABELS="${SCOPE_LABEL_KEY}=${scope},${SCOPE_RESTRICTED_LABEL_KEY}=${scope}"
  export SCOPE_NAME SCOPE_NAMESPACE SCOPE_NODES SCOPE_TAINT SCOPE_LABELS SCOPE_TAILSCALE_TAG \
    SCOPE_STORAGE_CLASS NODES HCLOUD_LOCATION HCLOUD_IMAGE KAFKA_REPLICAS KAFKA_RF KAFKA_MIN_ISR \
    SCYLLA_MEMBERS SCYLLA_RF
}

# provision::scope_node_names <scope> <nodes> -> "<scope>-1 ... <scope>-<nodes>", one per line
provision::scope_node_names() {
  local i
  for ((i = 1; i <= $2; i++)); do echo "$1-$i"; done
}

# Placement of a scope's data-layer pods (tools/k3s/kafka.sh, tools/k3s/scylla.sh).
# provision::scope_affinity_yaml <indent> <node> <scope> <anti-affinity labels> -> the nodeAffinity
# and podAntiAffinity entries of a pod affinity (a Strimzi pod template's affinity, a
# ScyllaCluster rack's placement), every line indented by <indent> spaces.
#   <node>   required kubernetes.io/hostname (the static PV's node), or empty
#   <scope>  required SCOPE_LABEL_KEY=<scope>, or empty
#   <anti-affinity labels>  "k=v k=v": no two pods with these labels on one host, or empty
provision::scope_affinity_yaml() {
  local pad node="$2" scope="$3" anti="$4" kv
  pad=$(printf '%*s' "$1" '')
  {
    if [[ -n "$node" || -n "$scope" ]]; then
      echo "nodeAffinity:"
      echo "  requiredDuringSchedulingIgnoredDuringExecution:"
      echo "    nodeSelectorTerms:"
      echo "      - matchExpressions:"
      if [[ -n "$node" ]]; then
        echo "          - key: kubernetes.io/hostname"
        echo "            operator: In"
        echo "            values:"
        echo "              - ${node}"
      fi
      if [[ -n "$scope" ]]; then
        echo "          - key: ${SCOPE_LABEL_KEY}"
        echo "            operator: In"
        echo "            values:"
        echo "              - \"${scope}\""
      fi
    fi
    if [[ -n "$anti" ]]; then
      echo "podAntiAffinity:"
      echo "  requiredDuringSchedulingIgnoredDuringExecution:"
      echo "    - labelSelector:"
      echo "        matchLabels:"
      for kv in $anti; do
        echo "          ${kv%%=*}: ${kv#*=}"
      done
      echo "      topologyKey: kubernetes.io/hostname"
    fi
  } | sed "s/^/${pad}/"
}

# provision::scope_tolerations_yaml <indent> <scope> -> a tolerations list for the scope's taint
provision::scope_tolerations_yaml() {
  local pad
  pad=$(printf '%*s' "$1" '')
  printf '%s\n' "tolerations:" "  - key: ${SCOPE_LABEL_KEY}" "    operator: Equal" \
    "    value: \"$2\"" "    effect: NoSchedule" | sed "s/^/${pad}/"
}

# provision::scope_pod_template_yaml <indent> <node> <scope> <anti-affinity labels> -> a Strimzi `template:`
# with a pod affinity (and the scope's toleration), starting with a newline; empty when
# there is nothing to place (no node pin, no scope)
provision::scope_pod_template_yaml() {
  local i="$1" pad
  [[ -n "$2" || -n "$3" ]] || return 0
  pad=$(printf '%*s' "$i" '')
  printf '\n%stemplate:\n%s  pod:\n%s    affinity:\n' "$pad" "$pad" "$pad"
  provision::scope_affinity_yaml $((i + 6)) "$2" "$3" "$4"
  if [[ -n "$3" ]]; then
    provision::scope_tolerations_yaml $((i + 4)) "$3"
  fi
}

# Validate that kubectl context matches the environment being provisioned
# Usage: provision::validate_kubectl_context
# Requires ENV_NAME to be set
# Returns 0 if context matches, 1 otherwise and prints error with instructions
provision::validate_kubectl_context() {
  if [[ -z "${ENV_NAME:-}" ]]; then
    provision::error "ENV_NAME not set - cannot validate kubectl context"
    return 1
  fi
  
  if ! command -v kubectl >/dev/null 2>&1; then
    provision::warn "kubectl not found - skipping context validation"
    return 0
  fi
  
  local current_context
  current_context=$(kubectl config current-context 2>/dev/null || echo "")
  
  if [[ -z "$current_context" ]]; then
    provision::error "No kubectl context is currently set"
    provision::error ""
    provision::error "Available contexts:"
    kubectl config get-contexts -o name 2>/dev/null | sed 's/^/  /' || true
    provision::error ""
    provision::error "To switch context, run:"
    provision::error "  kubectl config use-context <context-name>"
    return 1
  fi
  
  # Check if current context name contains the environment name
  # This handles contexts like "default", "k3s-cit", "cit", etc.
  if [[ "$current_context" != *"$ENV_NAME"* ]]; then
    provision::error "kubectl context mismatch!"
    provision::error ""
    provision::error "  Environment:     ${ENV_NAME}"
    provision::error "  Current context: ${current_context}"
    provision::error ""
    provision::error "Available contexts:"
    kubectl config get-contexts -o name 2>/dev/null | sed 's/^/  /' || true
    provision::error ""
    provision::error "To switch to the correct context, run:"
    provision::error "  kubectl config use-context <context-name>"
    provision::error ""
    provision::error "Expected context name to contain: ${ENV_NAME}"
    return 1
  fi
  
  provision::info "kubectl context validated: ${current_context} (matches ${ENV_NAME})"
  return 0
}

# Stdin without quotes and backslashes, and without blanks at the ends: what `xargs` makes of a
# credential file. xargs itself starts /bin/echo with the text as an argument.
provision::trim() { awk '{ gsub(/["\047\\]/, ""); $1 = $1; print }'; }

# --- Cloudflare DNS Management ---
# Read Cloudflare API token from secrets file
# Sets CF_API_TOKEN global variable if successful
provision::cloudflare_read_token() { provision::without_xtrace provision::_cloudflare_read_token; }
provision::_cloudflare_read_token() {
  local envs_root
  envs_root=$(provision::envs_root)
  local cf_file="${envs_root}/shared/secrets.plain/cloudflare.yaml"
  if [[ ! -f "$cf_file" ]]; then
    return 1
  fi
  
  # Try multiple parsing strategies for YAML
  # 1. Look for 'cloudflare-api-token: <value>' or similar
  CF_API_TOKEN=$(grep -iE '^[[:space:]]*(cloudflare[-_]?api[-_]?token|api[-_]?token|token|api[-_]?key)[[:space:]]*:[[:space:]]*' "$cf_file" | head -1 | sed -E 's/^[^:]*:[[:space:]]*//' | provision::trim)
  
  # 2. If not found, try looking for any line with a token-like value (long alphanumeric string)
  if [[ -z "${CF_API_TOKEN:-}" || "${CF_API_TOKEN}" == "cloudflare-api-token" ]]; then
    CF_API_TOKEN=$(grep -oE '[A-Za-z0-9_-]{32,}' "$cf_file" | head -1)
  fi
  
  if [[ -z "${CF_API_TOKEN:-}" || "${CF_API_TOKEN}" == "cloudflare-api-token" ]]; then
    return 1
  fi
  
  [[ -n "${CF_API_TOKEN:-}" ]]
}

# Curl wrapper for Cloudflare API
# Usage: provision::cloudflare_api METHOD PATH [curl-args...]
provision::cloudflare_api() { provision::without_xtrace provision::_cloudflare_api "$@"; }
provision::_cloudflare_api() {
  local method="$1" path="$2"; shift 2
  local url="https://api.cloudflare.com/client/v4${path}"
  local response
  response=$(curl -sS -X "$method" "$url" \
    -K <(provision::curl_auth_cfg Bearer "$CF_API_TOKEN") \
    -H "Content-Type: application/json" \
    "$@")
  printf "%s" "$response"
}

# Create or update a DNS A record in Cloudflare
# Usage: provision::cloudflare_create_or_update_dns_record ZONE_ID NAME IP
provision::cloudflare_create_or_update_dns_record() {
  local zone_id="$1" name="$2" ip="$3"
  
  # Require jq for JSON parsing
  if ! command -v jq >/dev/null 2>&1; then
    provision::warn "jq is required for Cloudflare DNS management. Install jq and retry."
    return 1
  fi
  
  # Check if record exists
  local existing record_id
  existing=$(provision::cloudflare_api GET "/zones/${zone_id}/dns_records?type=A&name=${name}" 2>/dev/null)
  record_id=$(printf '%s' "$existing" | jq -r '.result[0].id // empty' 2>/dev/null)
  
  if [[ -n "$record_id" && "$record_id" != "null" ]]; then
    # Record exists, check if IP matches
    local current_ip
    current_ip=$(printf '%s' "$existing" | jq -r '.result[0].content // empty' 2>/dev/null)
    if [[ "$current_ip" == "$ip" ]]; then
      provision::info "DNS record already correct: ${name} -> ${ip}"
      return 0
    else
      provision::info "Updating DNS record: ${name} from ${current_ip} to ${ip}"
      local update_response
      update_response=$(provision::cloudflare_api PUT "/zones/${zone_id}/dns_records/${record_id}" \
        -d "{\"type\":\"A\",\"name\":\"${name}\",\"content\":\"${ip}\",\"ttl\":120,\"proxied\":false}" 2>/dev/null)
      if printf '%s' "$update_response" | jq -e '.success == true' >/dev/null 2>&1; then
        provision::info "Updated DNS record: ${name} -> ${ip}"
        return 0
      else
        provision::warn "Failed to update DNS record: ${name}"
        return 1
      fi
    fi
  else
    # Record doesn't exist, create it
    provision::info "Creating DNS record: ${name} -> ${ip}"
    local create_response
    create_response=$(provision::cloudflare_api POST "/zones/${zone_id}/dns_records" \
      -d "{\"type\":\"A\",\"name\":\"${name}\",\"content\":\"${ip}\",\"ttl\":120,\"proxied\":false}" 2>/dev/null)
    if printf '%s' "$create_response" | jq -e '.success == true' >/dev/null 2>&1; then
      provision::info "Created DNS record: ${name} -> ${ip}"
      return 0
    else
      provision::warn "Failed to create DNS record: ${name}"
      return 1
    fi
  fi
}

# Ensure a DNS A record exists in Cloudflare for the given hostname and IP
# Usage: provision::cloudflare_ensure_dns_record HOSTNAME IP
# This function derives the zone from HOSTNAME and creates/updates the A record
# Skips creation if a wildcard record already covers this hostname
provision::cloudflare_ensure_dns_record() {
  local hostname="$1" ip="$2"
  
  # Read Cloudflare API token
  if ! provision::cloudflare_read_token; then
    provision::warn "Cloudflare API token not found. Skipping DNS record creation for ${hostname}"
    return 1
  fi
  
  # Require jq for JSON parsing
  if ! command -v jq >/dev/null 2>&1; then
    provision::warn "jq is required for Cloudflare DNS management. Install jq and retry."
    return 1
  fi
  
  # Derive base domain (last two labels: domain.tld)
  local base_domain
  base_domain=$(printf '%s' "$hostname" | awk -F. '{if (NF>=2){print $(NF-1)"."$NF}else{print $0}}')
  
  # Find Cloudflare zone ID for the base domain
  local zones_response zone_id
  zones_response=$(provision::cloudflare_api GET "/zones?name=${base_domain}" 2>/dev/null)
  zone_id=$(printf '%s' "$zones_response" | jq -r '.result[0].id // empty' 2>/dev/null)
  
  if [[ -z "$zone_id" || "$zone_id" == "null" ]]; then
    provision::warn "Cloudflare zone not found for domain: ${base_domain}"
    return 1
  fi
  
  # Check for wildcard record that would cover this hostname
  # Extract parent domain for wildcard check (e.g., dex.env.domain.com -> *.env.domain.com)
  local parent_wildcard
  parent_wildcard=$(printf '%s' "$hostname" | awk -F. '{if (NF>2){printf "*." ; for(i=2;i<=NF;i++){printf "%s",$i; if(i<NF)printf "."}}else{print $0}}')
  
  if [[ "$parent_wildcard" != "$hostname" ]]; then
    local wildcard_check
    wildcard_check=$(provision::cloudflare_api GET "/zones/${zone_id}/dns_records?type=A&name=${parent_wildcard}" 2>/dev/null)
    local wildcard_exists
    wildcard_exists=$(printf '%s' "$wildcard_check" | jq -r '.result[0].id // empty' 2>/dev/null)
    
    if [[ -n "$wildcard_exists" && "$wildcard_exists" != "null" ]]; then
      local wildcard_ip
      wildcard_ip=$(printf '%s' "$wildcard_check" | jq -r '.result[0].content // empty' 2>/dev/null)
      provision::info "Skipping DNS record for ${hostname}: wildcard ${parent_wildcard} -> ${wildcard_ip} already exists"
      return 0
    fi
  fi
  
  # Create or update the DNS record
  provision::cloudflare_create_or_update_dns_record "$zone_id" "$hostname" "$ip"
}

# Check if a wildcard DNS record exists for a given hostname
# Usage: provision::cloudflare_check_wildcard HOSTNAME
# Returns 0 if wildcard exists, 1 otherwise
# Sets WILDCARD_PATTERN and WILDCARD_IP global variables if found
provision::cloudflare_check_wildcard() {
  local hostname="$1"
  
  # Read Cloudflare API token
  if ! provision::cloudflare_read_token; then
    return 1
  fi
  
  # Require jq for JSON parsing
  if ! command -v jq >/dev/null 2>&1; then
    return 1
  fi
  
  # Derive wildcard pattern (*.hostname)
  WILDCARD_PATTERN="*.${hostname}"
  
  # Derive base domain (last two labels: domain.tld)
  local base_domain
  base_domain=$(printf '%s' "$hostname" | awk -F. '{if (NF>=2){print $(NF-1)"."$NF}else{print $0}}')
  
  # Find Cloudflare zone ID for the base domain
  local zones_response zone_id
  zones_response=$(provision::cloudflare_api GET "/zones?name=${base_domain}" 2>/dev/null || true)
  zone_id=$(printf '%s' "$zones_response" | jq -r '.result[0].id // empty' 2>/dev/null || true)
  
  if [[ -z "$zone_id" || "$zone_id" == "null" ]]; then
    return 1
  fi
  
  # Check for wildcard record
  local wildcard_check wildcard_id
  wildcard_check=$(provision::cloudflare_api GET "/zones/${zone_id}/dns_records?type=A&name=${WILDCARD_PATTERN}" 2>/dev/null || true)
  wildcard_id=$(printf '%s' "$wildcard_check" | jq -r '.result[0].id // empty' 2>/dev/null || true)
  
  if [[ -n "$wildcard_id" && "$wildcard_id" != "null" ]]; then
    WILDCARD_IP=$(printf '%s' "$wildcard_check" | jq -r '.result[0].content // empty' 2>/dev/null || true)
    return 0
  fi
  
  return 1
}


# --- DNS vertical (provider-neutral entry points) ------------------------------
# The platform's only DNS needs are "make NAME resolve to IP" and "is NAME
# covered by a wildcard record". Scripts should call these provision::dns_*
# functions rather than a provider function directly; the provider behind them
# is selected by DNS_PROVIDER (default: cloudflare). Adding a provider means
# implementing these two operations for it -- see docs/VERTICALS.md.

# Usage: provision::dns_ensure_record HOSTNAME IP
provision::dns_ensure_record() {
  case "${DNS_PROVIDER:-cloudflare}" in
    cloudflare) provision::cloudflare_ensure_dns_record "$@" ;;
    *)
      provision::error "Unknown DNS_PROVIDER '${DNS_PROVIDER}' (see docs/VERTICALS.md)"
      return 1
      ;;
  esac
}

# Usage: provision::dns_check_wildcard HOSTNAME  (sets WILDCARD_IP on success)
provision::dns_check_wildcard() {
  case "${DNS_PROVIDER:-cloudflare}" in
    cloudflare) provision::cloudflare_check_wildcard "$@" ;;
    *)
      provision::error "Unknown DNS_PROVIDER '${DNS_PROVIDER}' (see docs/VERTICALS.md)"
      return 1
      ;;
  esac
}

# --- GitHub credentials (App + OAuth) -----------------------------------------
# Reads consolidated github-oauth-credentials.yaml and
# Read GitHub credentials from plain secrets files.
# Sets global variables:
#   GITHUB_APP_ID, GITHUB_APP_INSTALLATION_ID, GITHUB_APP_PRIVATE_KEY (from github-app-credentials.yaml)
#   GITHUB_CLIENT_ID, GITHUB_CLIENT_SECRET, GITHUB_ORG (from github-oauth-credentials.yaml if ENV_NAME is set)
# Returns 0 if GitHub App credentials are present.
provision::github_read_credentials() { provision::without_xtrace provision::_github_read_credentials "$@"; }
provision::_github_read_credentials() {
  local envs_root app_file oauth_file
  envs_root=$(provision::envs_root)
  app_file="${envs_root}/shared/secrets.plain/github-app-credentials.yaml"
  
  if [[ ! -f "$app_file" ]]; then
    provision::warn "GitHub app credentials file not found: $app_file"
    return 1
  fi
  
  # Read GitHub App credentials (required)
  GITHUB_APP_ID=$(provision::yaml_get "$app_file" .stringData.githubAppID)
  GITHUB_APP_INSTALLATION_ID=$(provision::yaml_get "$app_file" .stringData.githubAppInstallationID)
  GITHUB_APP_PRIVATE_KEY=$(provision::yaml_get "$app_file" .stringData.githubAppPrivateKey)
  
  # Read OAuth credentials from environment-specific file (optional)
  if [[ -n "${ENV_NAME:-}" ]]; then
    oauth_file="${envs_root}/${ENV_NAME}/secrets.plain/github-oauth-credentials.yaml"
    if [[ -f "$oauth_file" ]]; then
      GITHUB_CLIENT_ID=$(provision::yaml_get "$oauth_file" .stringData.githubClientID)
      GITHUB_CLIENT_SECRET=$(provision::yaml_get "$oauth_file" .stringData.githubClientSecret)
      GITHUB_ORG=${GITHUB_ORG:-$(provision::yaml_get "$oauth_file" .stringData.githubOrg)}
    fi
  fi

  if [[ -z "$GITHUB_APP_ID" || -z "$GITHUB_APP_INSTALLATION_ID" || -z "$GITHUB_APP_PRIVATE_KEY" ]]; then
    provision::warn "GitHub App credentials incomplete in $app_file: need stringData.githubAppID, .githubAppInstallationID, .githubAppPrivateKey (camelCase)"
    return 1
  fi
  return 0
}

# Create a short-lived GitHub App JWT using openssl
provision::github_app_mint_jwt() {
  local app_id="$1" private_key_pem="$2"
  if ! command -v openssl >/dev/null 2>&1; then
    provision::warn "openssl is required to mint GitHub App JWT"
    return 1
  fi
  local header payload now iat exp unsigned signature jwt
  header=$(printf '{"alg":"RS256","typ":"JWT"}' | openssl base64 -A | tr '+/' '-_' | tr -d '=')
  now=$(date +%s)
  iat=$((now-60))
  exp=$((now+540))
  payload=$(printf '{"iat":%s,"exp":%s,"iss":"%s"}' "$iat" "$exp" "$app_id" | openssl base64 -A | tr '+/' '-_' | tr -d '=')
  unsigned="${header}.${payload}"
  signature=$(printf '%s' "$unsigned" | openssl dgst -sha256 -sign <(printf '%s' "$private_key_pem") -binary | openssl base64 -A | tr '+/' '-_' | tr -d '=')
  jwt="${unsigned}.${signature}"
  printf '%s' "$jwt"
}

# curl config line for an Authorization header, so that the token is in no argument (see
# provision::curl_user_cfg):  curl -K <(provision::curl_auth_cfg Bearer "$token") URL
provision::curl_auth_cfg() {
  local t="${2//\\/\\\\}"
  t="${t//\"/\\\"}"
  printf 'header = "Authorization: %s %s"\n' "$1" "$t"
}

# Validate credentials: obtain installation token and check org accessibility.
provision::github_validate_credentials() { provision::without_xtrace provision::_github_validate_credentials "$@"; }
provision::_github_validate_credentials() {
  local api_url="${GITHUB_API_URL:-https://api.github.com}"
  local ok=0

  if ! provision::github_read_credentials; then
    provision::warn "Failed to read GitHub app credentials"
    return 1
  fi
  # OAuth credentials are optional for validation (only needed for SSO)
  if [[ -z "${GITHUB_ORG:-}" ]]; then
    provision::info "GITHUB_ORG not set. Skipping org accessibility check."
    provision::info "Set ENV_NAME to load OAuth credentials from envs/\${ENV_NAME}/secrets.plain/github-oauth-credentials.yaml"
  fi

  local jwt
  jwt=$(provision::github_app_mint_jwt "$GITHUB_APP_ID" "$GITHUB_APP_PRIVATE_KEY") || {
    provision::warn "Failed to mint GitHub App JWT"
    return 1
  }

  if ! command -v curl >/dev/null 2>&1; then
    provision::warn "curl is required to validate GitHub credentials"
    return 1
  fi

  local install_token_response install_token
  install_token_response=$(curl -sS -X POST \
    -K <(provision::curl_auth_cfg Bearer "$jwt") \
    -H "Accept: application/vnd.github+json" \
    "${api_url}/app/installations/${GITHUB_APP_INSTALLATION_ID}/access_tokens")
  install_token=$(printf '%s' "$install_token_response" | jq -r '.token // empty' 2>/dev/null)
  if [[ -z "$install_token" || "$install_token" == "null" ]]; then
    provision::warn "Failed to obtain GitHub App installation token"
    return 1
  fi

  # Optionally check org accessibility if org specified
  if [[ -n "${GITHUB_ORG:-}" ]]; then
    local org_resp
    org_resp=$(curl -sS -K <(provision::curl_auth_cfg token "$install_token") -H "Accept: application/vnd.github+json" "${api_url}/orgs/${GITHUB_ORG}")
    local message
    message=$(printf '%s' "$org_resp" | jq -r '.message // empty' 2>/dev/null)
    if [[ "$message" == "Not Found" || "$message" == "Resource not accessible by integration" ]]; then
      provision::warn "Installation token cannot access org '${GITHUB_ORG}'"
      ok=1
    fi
  fi

  if [[ $ok -ne 0 ]]; then
    return 1
  fi
  return 0
}

# Get GitHub App installation token
# Usage: provision::github_get_installation_token
# Requires: GITHUB_APP_ID, GITHUB_APP_INSTALLATION_ID, GITHUB_APP_PRIVATE_KEY to be set
# Returns: Installation token via stdout
provision::github_get_installation_token() { provision::without_xtrace provision::_github_get_installation_token "$@"; }
provision::_github_get_installation_token() {
  local api_url="${GITHUB_API_URL:-https://api.github.com}"
  
  if ! provision::github_read_credentials; then
    provision::error "Failed to read GitHub App credentials"
    return 1
  fi
  
  local jwt
  jwt=$(provision::github_app_mint_jwt "$GITHUB_APP_ID" "$GITHUB_APP_PRIVATE_KEY") || {
    provision::error "Failed to mint GitHub App JWT"
    return 1
  }
  
  if ! command -v curl >/dev/null 2>&1 || ! command -v jq >/dev/null 2>&1; then
    provision::error "curl and jq are required to get installation token"
    return 1
  fi
  
  local token_response token
  token_response=$(curl -sS -X POST \
    -K <(provision::curl_auth_cfg Bearer "$jwt") \
    -H "Accept: application/vnd.github+json" \
    "${api_url}/app/installations/${GITHUB_APP_INSTALLATION_ID}/access_tokens")
  
  token=$(printf '%s' "$token_response" | jq -r '.token // empty' 2>/dev/null)
  
  if [[ -z "$token" || "$token" == "null" ]]; then
    provision::error "Failed to obtain GitHub App installation token"
    # Not the response as it is: it can hold the token.
    provision::error "GitHub's message: $(printf '%s' "$token_response" | jq -r '.message // "none"' 2>/dev/null || echo "no readable answer")"
    return 1
  fi
  
  printf '%s' "$token"
}


# --- Git-forge vertical accessor ----------------------------------------------
# Single place that answers "which org owns this environment". GitHub is the
# only git/identity/CI provider today; scripts that need just the org name
# should call this instead of re-deriving the oauth file path and yq
# expression -- it is the seam a future forge provider plugs into
# (see docs/VERTICALS.md).
# Usage: org=$(provision::git_org [env-name])
provision::git_org() {
  local env_name="${1:-${ENV_NAME:-}}"
  if [[ -z "$env_name" ]]; then
    provision::error "provision::git_org: no environment name (pass one or set ENV_NAME)"
    return 1
  fi
  local envs_root="${ENVS_ROOT:-$(provision::envs_root)}"
  local oauth_file="${envs_root}/${env_name}/secrets.plain/github-oauth-credentials.yaml"
  if [[ ! -f "$oauth_file" ]]; then
    provision::error "GitHub OAuth credentials file not found: $oauth_file"
    return 1
  fi
  provision::yaml_get "$oauth_file" .stringData.githubOrg
}

# --- Reading live objects: "not there" only when the server says so ---
# A provisioner that takes a failed read for "not there" installs over what runs, or writes a new
# password over the one in use. Each function here returns 1 after an error when the read fails for
# any other reason (a timeout, no permission, an unknown resource type), so call it as
#   x=$(provision::read_live ...) || exit 1      (return 1 in a function that runs under || or if;
# and not in `local x=$(...)`, which loses the status).

# One read as kubectl prints it; empty output means the API server answered that the object is not
# there. A field that the object does not have is empty too: to ask whether an object is there, read
# `-o name`. What the helper reads stays out of a trace; the caller's own assignment does not.
# Usage: provision::read_live WHAT KUBECTL_GET_ARG...
provision::read_live() { provision::without_xtrace provision::_read_live "$@"; }
provision::_read_live() {
  local what="$1" out; shift
  if ! out=$(kubectl "$@" --ignore-not-found); then
    provision::error "Could not read ${what} (kubectl's error is above), so this script cannot tell whether it is there."
    provision::error "Stopping before anything is installed or changed on that guess; re-run when the cluster answers."
    return 1
  fi
  printf '%s' "$out"
}

# The values of KEY... in a Secret, as one JSON object {"<key>": "<value>"}; empty output means the API
# server answered that there is no such Secret. A Secret that is there without one of the keys, or with
# an empty or undecodable one, is an error that names the key: a new value beside what runs would not
# be the one in use. Take a value out with a pipe: printf '%s' "$x" | jq -j '."<key>"'
# Usage: provision::read_secret NAMESPACE SECRET KEY...
provision::read_secret() { provision::without_xtrace provision::_read_secret "$@"; }
provision::_read_secret() {
  local ns="$1" name="$2" doc bad; shift 2
  doc=$(provision::_read_live "Secret ${ns}/${name}" -n "$ns" get secret "$name" -o json) || return 1
  [[ -n "$doc" ]] || return 0
  bad=$(printf '%s' "$doc" | jq -rs '(if length != 1 or .[0].kind != "Secret" then error("no Secret") else .[0].data // {} end) as $d
      | [$ARGS.positional[] | select(. as $k | (try ($d[$k] // "" | @base64d) catch "") == "")] | join(", ")' --args "$@" 2>/dev/null) || {
    provision::error "Could not read Secret ${ns}/${name}: kubectl's answer is not a Secret. Nothing was changed on that guess; re-run."
    return 1
  }
  if [[ -n "$bad" ]]; then
    provision::error "Secret ${ns}/${name} is there, but has no usable value for: ${bad}"
    provision::error "A new value would not be the one in use, so none is generated. Put the one in use back (a new one only if there never was one), then re-run:"
    provision::error "  kubectl -n ${ns} edit secret ${name}"
    return 1
  fi
  printf '%s' "$doc" | jq -c '.data as $d | [$ARGS.positional[] | {key: ., value: ($d[.] | @base64d)}] | from_entries' --args "$@"
}

# The Helm releases of a namespace (or -A) as a JSON list. `helm list` alone stops at 256 releases and,
# in Helm 3, leaves out the pending ones, so the states are named and the limit is lifted. An answer
# that is not a list of releases with a name, namespace, status and chart is a failure, without a word
# from here: the caller says what it could not find out.
# Usage: provision::helm_releases -n NAMESPACE | -A
provision::helm_releases() (
  set -o pipefail
  helm list "$@" --deployed --failed --pending --uninstalling --superseded --max 0 -o json </dev/null |
    jq -cs 'def text: type == "string" and length > 0;
      if length == 1 and (.[0] | type) == "array"
        and all(.[0][]; (.name | text) and (.namespace | text) and (.status | text) and (.chart | text))
      then .[0] else error("helm list gave no list of releases with a name, namespace, status and chart") end'
)

# The status of a Helm release (deployed, failed, pending-install, ...), or another FIELD of its record
# (chart); empty when Helm answers that there is none. A release that was uninstalled with its history
# kept counts as none, as it does for Helm.
# Usage: provision::read_helm_release NAMESPACE RELEASE [FIELD]
provision::read_helm_release() {
  local value
  if ! value=$(set -o pipefail
      provision::helm_releases -n "$1" |
        jq -r --arg name "$2" --arg field "${3:-status}" '[.[] | select(.name == $name) | .[$field]][:1][]'); then
    provision::error "Could not read the Helm releases in ${1} (Helm's error is above), so this script cannot tell whether ${2} is installed."
    provision::error "Stopping before anything is installed or changed on that guess; re-run when the cluster answers."
    return 1
  fi
  printf '%s' "$value"
}

# --- Dex SSO Client Management ---

# True when a Deployment has finished its rollout and has a pod that can serve. A rollout alone is
# not enough: with zero replicas `rollout status` succeeds at once.
# Usage: provision::deployment_ready NAMESPACE DEPLOYMENT TIMEOUT
provision::deployment_ready() {
  local available
  kubectl -n "$1" rollout status "deploy/$2" --timeout="$3" >/dev/null 2>&1 || return 1
  available=$(kubectl -n "$1" get deploy "$2" -o jsonpath='{.status.availableReplicas}' 2>/dev/null) || return 1
  [[ "$available" =~ ^[1-9][0-9]*$ ]]
}

# Register or update a Dex static client and print its secret (messages go to stderr).
#
# A client's secret is in two places: the Dex configuration (ConfigMap dex-config) and the
# Kubernetes Secret dex-client-<id>. Dex's value wins, because the apps in use log in with it; a
# client without one gets the Secret's value, or a new one. Both places are read before the first
# write, a read that fails or a configuration that is not Dex's stops the run with nothing written,
# and every write is checked. A re-run that finds nothing to change writes nothing.
#
# The ConfigMap is replaced with the resourceVersion that was read, so a change that something else
# made in between is a conflict and not lost: the run starts again from what is there now, with the
# secret it had chosen; it stops when something else has replaced the Kubernetes Secret meanwhile. A
# secret that a shell variable cannot hold unchanged (a trailing newline, a NUL byte) is refused, and
# so is a change that would reach other clients (values shared through YAML anchors).
#
# Dex reads its configuration at start only. An annotation of its Deployment has the hash of the
# configuration it runs; when that is not the hash of the ConfigMap, Dex is restarted, also when this
# run had nothing to write. The restart takes the hash away; it is written only when Dex is ready and
# the ConfigMap is still the same. A change of the ConfigMap during the wait counts as a conflict too:
# Dex can have read either configuration, so then no hash stays. A run that ends in between, for
# whatever reason, leaves none, and the next one restarts Dex. A Deployment that never had one
# (installed by Helm, or last restarted by an older version of this script) is restarted once.
#
# kubectl's own message about a failed write is not shown: it can quote the object with the secret.
#
# The function runs with xtrace off. Secrets travel through pipes and through yq's environment,
# never in arguments or temporary files, so nothing is left to clean up after a failure or a signal
# and the caller's traps stay as they are. For the same reason: no here-documents or here-strings
# with a secret, bash writes those to a temporary file.
# Usage: provision::dex_register_client CLIENT_ID CLIENT_NAME REDIRECT_URIS [NAMESPACE_SSO]
# Example: provision::dex_register_client "argocd" "Argo CD" "https://argocd.example.com/callback,https://argocd.example.com/auth/callback"
provision::dex_register_client() {
  if [[ -z "${1:-}" || -z "${2:-}" || -z "${3:-}" ]]; then
    provision::error "Usage: provision::dex_register_client CLIENT_ID CLIENT_NAME REDIRECT_URIS [NAMESPACE_SSO]"
    return 1
  fi
  provision::without_xtrace provision::_dex_register_client "$1" "$2" "$3" "${4:-sso}"
}

# Print the secret that the live Dex configuration holds for a client, in base64: $( ) would drop a
# trailing newline of the value itself. Returns 4 when the configuration was read and has none, 1 when
# it could not be read. The caller keeps xtrace off.
# Usage: provision::dex_client_secret_b64 CLIENT_ID [NAMESPACE_SSO]
provision::dex_client_secret_b64() { provision::without_xtrace provision::_dex_client_secret_b64 "$1" "${2:-sso}"; }
provision::_dex_client_secret_b64() {
  local doc
  doc=$(provision::_dex_config "$2") && doc=$(printf '%s\n' "$doc" | provision::_dex_config_yaml | provision::_dex_client "$1") || return 1
  # jq -e: 4 when nothing came out.
  printf '%s\n' "$doc" | jq -er 'select(length == 1) | .[0].secret // "" | select(. != "") | tostring | @base64'
}

# stdin: a Dex configuration. True when it is one: a single map with an issuer, and staticClients,
# if there are any, a list.
provision::_dex_config_valid() {
  yq eval -o=json -I=0 '.' - 2>/dev/null | jq -se 'length == 1 and (.[0] | type == "object"
    and (.issuer | type == "string" and length > 0)
    and ((.staticClients // []) | type == "array"))' >/dev/null 2>&1
}

# stdin: a Dex configuration. Counts what it would lose or change unseen when it is read as JSON, as
# "<merge keys> <maps with a key twice> <keys that are an alias> <client ids and secrets that are not
# text> <public values that are not true or false> <keys that are not text>": yq leaves out what a
# merge key (<<) brings in, of a key given twice only the last value counts, and 0123 without quotes
# becomes 123. Dex and Helm read YAML 1.1, where yes, no, on, off, y and n without quotes are
# booleans; for yq they are text. A key with a tag (!!binary c2VjcmV0 is "secret") is not seen under
# its name, and neither is an alias used as a key (*name : value): a change would add the real key
# beside it. An alias of a value is read as that value. The aliases are counted before the first
# explode(.), which replaces them in the whole document.
provision::_dex_config_lossy() {
  yq eval '"^([yY]|yes|Yes|YES|on|On|ON|[nN]|no|No|NO|off|Off|OFF)$" as $bool11 | [
    ([.. | select(kind == "map") | keys | .[] | select(. == "<<")] | length),
    ([.. | select(kind == "map") | keys | select(length != (unique | length))] | length),
    ([.. | select(kind == "map") | keys | .[] | select(kind == "alias")] | length),
    ([explode(.) | .staticClients[] | (.id, .secret) | select((tag != "!!str" and tag != "!!null") or (style == "" and (tostring | test($bool11))))] | length),
    ([explode(.) | .staticClients[] | .public | select(tag != "!!null" and (tag != "!!bool" or (tostring | test("^(true|True|TRUE|false|False|FALSE)$") | not)))] | length),
    ([.. | select(kind == "map") | keys | .[] | select(tag != "!!str")] | length)
  ] | join(" ")' - 2>/dev/null
}

# stdin: a Dex configuration. Prints its clients with this id as a JSON array.
provision::_dex_client() {
  yq eval -o=json -I=0 '.' - | jq -c --arg id "$1" '[(.staticClients // [])[] | select(.id == $id)]'
}

# stdin: a Dex configuration. Prints all of it but the clients with this id, as JSON to compare.
provision::_dex_config_without() {
  yq eval -o=json -I=0 '.' - | jq -ceS --arg id "$1" '.staticClients = [(.staticClients // [])[] | select(.id != $id)]'
}

# stdin: the output of _dex_client. Prints which of these comma-separated redirect URIs the client
# lacks, as a JSON array.
provision::_dex_missing_uris() {
  jq -ce --arg uris "$1" '($uris | split(",") | map(select(length > 0))) - (.[0].redirectURIs // []) | unique'
}

# stdin: the ConfigMap dex-config as JSON. Prints its config.yaml to the byte; for a pipe, since $( )
# would drop trailing newlines, which can belong to the last value.
provision::_dex_config_yaml() { jq -j '.data."config.yaml" // ""'; }

# stdin: the ConfigMap dex-config as JSON. Prints the SHA-256 of its config.yaml.
provision::_dex_config_hash() {
  local hash
  hash=$(provision::_dex_config_yaml | openssl dgst -sha256 -r | cut -d' ' -f1) && [[ "$hash" =~ ^[0-9a-f]{64}$ ]] || {
    provision::error "Could not compute the hash of the Dex configuration"
    return 1
  }
  printf '%s\n' "$hash"
}

# Print the ConfigMap dex-config of a namespace as JSON; fails, and prints none, when it cannot be
# read, does not exist, holds no Dex configuration, or one that cannot be read without a loss.
provision::_dex_config() {
  local namespace_sso="$1" doc lossy why=""
  doc=$(kubectl -n "$namespace_sso" get configmap dex-config --ignore-not-found -o json) || {
    provision::error "Could not read ConfigMap 'dex-config' in namespace '${namespace_sso}'"
    return 1
  }
  if [[ -z "$doc" ]]; then
    provision::error "Dex ConfigMap 'dex-config' not found in namespace '${namespace_sso}'"
    provision::error ""
    provision::error "This means Dex has not been provisioned yet."
    provision::error ""
    provision::error "To fix this:"
    provision::error "  1. Run: tools/k3s/identity.sh <env-name>"
    provision::error ""
    provision::error "Debug commands:"
    provision::error "  kubectl get ns ${namespace_sso}"
    provision::error "  kubectl -n ${namespace_sso} get configmap"
    return 1
  fi
  lossy=$(printf '%s\n' "$doc" | provision::_dex_config_yaml | provision::_dex_config_lossy) || lossy=""
  case "$lossy" in
    [1-9]*) why="a YAML merge key (<<)" ;;
    "0 "[1-9]*) why="a map with the same key twice" ;;
    "0 0 "[1-9]*) why="an alias as a key (*name : value)" ;;
    "0 0 0 "[1-9]*) why="a client whose id or secret is not text, such as a number or yes without quotes" ;;
    "0 0 0 0 "[1-9]*) why="a client whose public is not true or false" ;;
    "0 0 0 0 0 "[1-9]*) why="a key that is not plain text, such as a number or one with a tag (!!binary)" ;;
  esac
  if [[ -n "$why" ]]; then
    provision::error "ConfigMap 'dex-config' in namespace '${namespace_sso}' has ${why}: a client secret could get lost, so this stops here"
    provision::error "  Write the values out where they are used, each key once, an id or a secret in quotes, public as true or false:"
    provision::error "    kubectl -n ${namespace_sso} edit configmap dex-config"
    return 1
  fi
  if [[ "$lossy" != "0 0 0 0 0 0" ]] || ! printf '%s\n' "$doc" | provision::_dex_config_yaml | provision::_dex_config_valid; then
    provision::error "ConfigMap 'dex-config' in namespace '${namespace_sso}' holds no usable Dex configuration"
    provision::error "  (config.yaml must be a map with an issuer; staticClients, if set, a list)"
    provision::error "  Look at it:  kubectl -n ${namespace_sso} get configmap dex-config -o yaml"
    provision::error "  A new environment gets it from:  tools/k3s/identity.sh <env-name>"
    return 1
  fi
  printf '%s\n' "$doc"
}

# Print the value of the Kubernetes Secret dex-client-<id> in base64; nothing when there is no such
# Secret. A read that fails is an error, not an absent Secret.
provision::_dex_client_k8s_secret() { # CLIENT_ID NAMESPACE_SSO
  kubectl -n "$2" get secret "dex-client-$1" --ignore-not-found -o jsonpath='{.data.secret}' || {
    provision::error "Could not read Secret 'dex-client-$1' in namespace '$2'"
    return 1
  }
}

# Print the hash of the configuration that Dex runs: "unknown" when its Deployment does not say,
# "no-deployment" when there is none. A read that fails is an error.
PROVISION_DEX_HASH_ANNOTATION="infra-skills/dex-config-sha256"
provision::_dex_loaded_hash() { # NAMESPACE_SSO
  local doc
  doc=$(kubectl -n "$1" get deploy dex --ignore-not-found -o json) || {
    provision::error "Could not read Deployment 'dex' in namespace '$1'"
    return 1
  }
  if [[ -z "$doc" ]]; then echo no-deployment; return 0; fi
  printf '%s\n' "$doc" | jq -er --arg a "$PROVISION_DEX_HASH_ANNOTATION" '.metadata.annotations[$a] // "unknown"' || {
    provision::error "Could not read the annotations of Deployment 'dex' in namespace '$1'"
    return 1
  }
}

# Note on Dex's Deployment which configuration Dex runs; an empty HASH takes the note back. It is an
# annotation of the Deployment itself, not of the pod template, so it does not restart Dex.
provision::_dex_note_hash() { # NAMESPACE_SSO HASH
  local patch
  patch=$(jq -nc --arg a "$PROVISION_DEX_HASH_ANNOTATION" --arg h "$2" '{metadata: {annotations: {($a): (if $h == "" then null else $h end)}}}') &&
    kubectl -n "$1" patch deployment dex --type=merge -p "$patch" >/dev/null
}

# Say that an object with a secret could not be written, without kubectl's message: that can quote the
# object. The caller keeps xtrace off.
provision::_secret_write_error() { # OBJECT NAMESPACE KUBECTL_EXIT_STATUS KUBECTL_MESSAGE
  local reason="reason not known"
  case "$4" in
    *"(Conflict)"*) reason="conflict" ;;
    *"(Forbidden)"*|*"(Unauthorized)"*) reason="not permitted" ;;
    *" is invalid:"*|*"(BadRequest)"*) reason="refused as invalid" ;;
    *"Unable to connect to the server"*|*"The connection to the server"*) reason="cluster not reachable" ;;
  esac
  provision::error "Could not write $1 in namespace '$2': kubectl exit status $3, ${reason} (its message is not shown, it can hold the secret)"
}

provision::_dex_secrets_differ() { # CLIENT_ID
  provision::error "After the update, the secret of Dex client '$1' is not the same in ConfigMap 'dex-config' and in Secret 'dex-client-$1'; re-run"
}

# Print the value behind BASE64. Returns 2 when a shell variable or jq would not carry it unchanged,
# 1 when that could not be found out.
provision::_dex_decode() { # BASE64 WHERE
  local value again
  value=$(printf '%s' "$1" | base64 -d) || { provision::error "The secret in $2 is not valid base64"; return 1; }
  again=$(printf '%s' "$value" | jq -Rrs '@base64') || { provision::error "Could not check the secret in $2"; return 1; }
  if [[ "$again" != "$1" ]]; then
    provision::error "The secret in $2 ends in a newline or holds a NUL byte or other bytes that are not text."
    provision::error "  This script cannot copy such a value unchanged, so it was left as it is."
    return 2
  fi
  printf '%s' "$value"
}

# A conflict, or a change while Dex restarted (exit code 75 of an attempt), starts again from a fresh
# read. client_secret belongs to this function: a secret that one attempt chose is the one of the next.
provision::_dex_register_client() {
  local client_secret="" attempt rc
  for attempt in 1 2 3 4 5; do
    rc=0; provision::_dex_register_attempt "$@" || rc=$?
    [[ "$rc" == 75 ]] || return "$rc"
    provision::warn "Something else changed ConfigMap 'dex-config' in the meantime (attempt ${attempt} of 5)"
  done
  provision::error "ConfigMap 'dex-config' kept changing; Dex client '$1' may not be registered as asked, and Dex may run an older configuration. Find out what writes it, then re-run"
  return 1
}

provision::_dex_register_attempt() {
  local client_id="$1" client_name="$2" redirect_uris="$3" namespace_sso="$4"
  local chosen_before="$client_secret" # by an earlier attempt, which has written it to the Kubernetes Secret

  # --- Read and check everything first ---
  local config_map version client client_count no_secret dex_b64 dex_secret stored_b64 stored_secret missing_uris loaded
  config_map=$(provision::_dex_config "$namespace_sso") || return 1
  # shellcheck disable=SC2015  # not if-then-else: any step that fails ends in the error
  version=$(printf '%s\n' "$config_map" | jq -er '.metadata.resourceVersion | select(. != "")') &&
    client=$(printf '%s\n' "$config_map" | provision::_dex_config_yaml | provision::_dex_client "$client_id") &&
    client_count=$(printf '%s\n' "$client" | jq 'length') && [[ "$client_count" =~ ^[0-9]+$ ]] &&
    no_secret=$(printf '%s\n' "$client" | jq '.[0] | .public == true or (.secretEnv // "") != ""') &&
    [[ "$no_secret" == true || "$no_secret" == false ]] &&
    dex_b64=$(printf '%s\n' "$client" | jq -r '.[0].secret // "" | tostring | @base64') &&
    missing_uris=$(printf '%s\n' "$client" | provision::_dex_missing_uris "$redirect_uris") || {
    provision::error "Could not read the clients or the resourceVersion of ConfigMap 'dex-config'"
    return 1
  }
  stored_b64=$(provision::_dex_client_k8s_secret "$client_id" "$namespace_sso") || return 1
  loaded=$(provision::_dex_loaded_hash "$namespace_sso") || return 1
  if [[ "$client_count" -gt 1 ]]; then
    provision::error "The Dex configuration has ${client_count} clients with the id '${client_id}'; keep one and re-run"
    return 1
  fi
  local rc=0
  dex_secret=$(provision::_dex_decode "$dex_b64" "ConfigMap 'dex-config', client '${client_id}',") || rc=$?
  if [[ "$rc" == 2 ]]; then
    provision::error "  Write it on one line there (a block scalar, 'secret: |', adds a newline):"
    provision::error "    kubectl -n ${namespace_sso} edit configmap dex-config"
    provision::error "  Give the app the same value, delete Secret 'dex-client-${client_id}' if there is one, and re-run."
  fi
  [[ "$rc" == 0 ]] || return 1
  stored_secret=$(provision::_dex_decode "$stored_b64" "Secret 'dex-client-${client_id}', namespace '${namespace_sso}',") || rc=$?
  if [[ "$rc" == 2 ]]; then
    if [[ -n "$dex_secret" ]]; then
      provision::error "  Dex has a usable secret for this client. Delete the Secret and re-run, it is written again with Dex's value:"
    else
      provision::error "  Write it again without that (printf instead of echo), or delete it and re-run to get a new secret; the app needs the same one:"
    fi
    provision::error "    kubectl -n ${namespace_sso} delete secret dex-client-${client_id}"
  fi
  [[ "$rc" == 0 ]] || return 1

  # Dex refuses to start on a client with both secret and secretEnv, and a public client with a secret
  # no longer admits its users. When nothing has to change, the client stays as it is and passes.
  if [[ "$no_secret" == true && ( -z "$dex_secret" || "$missing_uris" != "[]" ) ]]; then
    provision::error "Dex client '${client_id}' is public or takes its secret from secretEnv; this script does not change such a client"
    return 1
  fi

  # --- One authoritative secret ---
  if [[ -n "$dex_secret" ]]; then
    provision::info "Dex client '${client_id}' already defined - keeping its secret"
    client_secret="$dex_secret"
  else
    if [[ "$client_count" == 1 ]]; then
      provision::warn "Existing Dex client '${client_id}' has no secret in config; it gets the one of the Kubernetes Secret, or a new one"
    fi
    if [[ -n "$client_secret" ]]; then
      provision::info "Keeping the secret chosen before the conflict for '${client_id}'"
    elif [[ -n "$stored_secret" ]]; then
      provision::info "Using existing Dex client secret for '${client_id}'"
      client_secret="$stored_secret"
    else
      provision::info "Generating new Dex client secret for '${client_id}'"
      provision::random_base64 client_secret 32 || { provision::error "Could not generate a client secret"; return 1; }
    fi
  fi

  if [[ -n "$chosen_before" && -n "$stored_secret" && "$stored_secret" != "$chosen_before" && "$stored_secret" != "$client_secret" ]]; then
    provision::error "Something else replaced Secret 'dex-client-${client_id}' in namespace '${namespace_sso}' while this ran; it was left as it is"
    provision::error "  Find out what writes it, then re-run: Dex client '${client_id}' may not be registered as asked"
    return 1
  fi

  # --- The new configuration, when it has to change ---
  local new_config="" change="" # new_config: config.yaml as a JSON string
  # shellcheck disable=SC2016  # a yq expression
  if [[ "$client_count" == 0 ]]; then
    provision::info "Registering new Dex client '${client_id}'"
    change='.staticClients = ((.staticClients // []) + [{"id": strenv(DEX_REG_ID), "name": strenv(DEX_REG_NAME), "redirectURIs": env(DEX_REG_URIS), "secret": strenv(DEX_REG_SECRET)}])'
  elif [[ -z "$dex_secret" || "$missing_uris" != "[]" ]]; then
    provision::info "Updating Dex client '${client_id}' (redirect URIs to add: ${missing_uris})"
    change='with(.staticClients[] | select(.id == strenv(DEX_REG_ID)); .secret = strenv(DEX_REG_SECRET) | .redirectURIs = ((.redirectURIs // []) + env(DEX_REG_URIS)))'
  else
    provision::info "✓ Dex client '${client_id}' already has its secret and redirect URIs"
  fi
  if [[ -n "$change" ]]; then
    new_config=$(printf '%s\n' "$config_map" | provision::_dex_config_yaml | DEX_REG_ID="$client_id" DEX_REG_NAME="$client_name" \
      DEX_REG_URIS="$missing_uris" DEX_REG_SECRET="$client_secret" yq eval "$change" - | jq -Rsc .) || new_config=""
    if ! printf '%s\n' "$new_config" | jq -j . | provision::_dex_config_valid; then
      provision::error "Could not build the new Dex configuration; it was not changed"
      return 1
    fi
    # A value shared through a YAML anchor changes for other clients as well, or not at all.
    local others others_new still_missing
    # shellcheck disable=SC2015  # not if-then-else: any step that fails ends in the error
    others=$(printf '%s\n' "$config_map" | provision::_dex_config_yaml | provision::_dex_config_without "$client_id") &&
      others_new=$(printf '%s\n' "$new_config" | jq -j . | provision::_dex_config_without "$client_id") &&
      still_missing=$(printf '%s\n' "$new_config" | jq -j . | provision::_dex_client "$client_id" | provision::_dex_missing_uris "$redirect_uris") &&
      [[ "$others" == "$others_new" && "$still_missing" == "[]" ]] || {
      provision::error "Could not change Dex client '${client_id}' and nothing else in the Dex configuration; it was not changed"
      provision::error "  Clients that share values through YAML anchors (&name, *name) cause this. Write the values out for each client:"
      provision::error "    kubectl -n ${namespace_sso} edit configmap dex-config"
      return 1
    }
  fi

  # --- Write, each object at most once. The Secret goes first: when the next step fails, a re-run
  # finds a new secret there and uses the same one. ---
  local doc want_b64 stored_now answer wrote=false
  want_b64=$(printf '%s' "$client_secret" | jq -Rrs '@base64') && [[ -n "$want_b64" ]] || {
    provision::error "Could not encode the client secret"
    return 1
  }
  if [[ "$stored_b64" != "$want_b64" ]]; then
    doc=$(printf '%s' "$client_secret" | jq -Rs --arg name "dex-client-${client_id}" --arg ns "$namespace_sso" \
      '{apiVersion: "v1", kind: "Secret", metadata: {name: $name, namespace: $ns}, type: "Opaque", data: {secret: @base64}}') || {
      provision::error "Could not build Secret 'dex-client-${client_id}'"
      return 1
    }
    answer=$(printf '%s\n' "$doc" | kubectl apply -f - 2>&1) || {
      provision::_secret_write_error "Secret 'dex-client-${client_id}'" "$namespace_sso" "$?" "$answer"
      provision::error "  The Dex configuration was not changed"
      return 1
    }
    wrote=true
  fi
  if [[ -n "$new_config" ]]; then
    # The object as it was read, with its labels, annotations, other keys and resourceVersion.
    doc=$(printf '%s\n%s\n' "$config_map" "$new_config" | jq -sc --arg v "$version" \
      '.[1] as $config | .[0] | .data."config.yaml" = $config | .metadata.resourceVersion = $v') || {
      provision::error "Could not build ConfigMap 'dex-config'; it was not changed"
      return 1
    }
    answer=$(printf '%s\n' "$doc" | kubectl -n "$namespace_sso" replace -f - 2>&1) || {
      rc=$?
      [[ "$answer" != *"(Conflict)"* ]] || return 75
      provision::_secret_write_error "ConfigMap 'dex-config'" "$namespace_sso" "$rc" "$answer"
      provision::error "  The change may have been made all the same. Re-run: that checks Dex client '${client_id}' again"
      return 1
    }
    wrote=true
  fi

  # --- What was written must be there: the same secret on both sides, the redirect URIs, and the
  # whole configuration when it was written ---
  if [[ "$wrote" == true ]]; then
    local final_client final_dex final_b64 final_config final_missing
    # shellcheck disable=SC2015  # not if-then-else: any step that fails ends in the error
    config_map=$(provision::_dex_config "$namespace_sso") &&
      final_config=$(printf '%s\n' "$config_map" | jq -c '.data."config.yaml"') &&
      final_client=$(printf '%s\n' "$config_map" | provision::_dex_config_yaml | provision::_dex_client "$client_id") &&
      final_dex=$(printf '%s\n' "$final_client" | jq -r 'if length == 1 then .[0].secret // "" | tostring | @base64 else "" end') &&
      final_missing=$(printf '%s\n' "$final_client" | provision::_dex_missing_uris "$redirect_uris") &&
      final_b64=$(provision::_dex_client_k8s_secret "$client_id" "$namespace_sso") || {
      provision::error "Could not check what was written for Dex client '${client_id}'; re-run"
      return 1
    }
    if [[ "$final_dex" != "$want_b64" || "$final_b64" != "$want_b64" ]]; then
      provision::_dex_secrets_differ "$client_id"
      return 1
    fi
    if [[ "$final_missing" != "[]" ]]; then
      provision::error "After the update, Dex client '${client_id}' lacks redirect URIs in ConfigMap 'dex-config': ${final_missing}; re-run"
      return 1
    fi
    if [[ -n "$new_config" && "$final_config" != "$new_config" ]]; then
      provision::error "After the update, ConfigMap 'dex-config' does not hold the configuration that was written for Dex client '${client_id}'; re-run"
      return 1
    fi
  fi

  local hash hash_now dex_started=false # dex_started: set by _dex_load
  hash=$(printf '%s\n' "$config_map" | provision::_dex_config_hash) || return 1
  provision::_dex_load "$namespace_sso" "$hash" "$loaded" || return 1
  # Dex may have read its configuration before a change that was made during the wait.
  # shellcheck disable=SC2015  # not if-then-else: any step that fails ends in the error
  config_map=$(provision::_dex_config "$namespace_sso") && hash_now=$(printf '%s\n' "$config_map" | provision::_dex_config_hash) || {
    provision::error "Could not check that Dex runs the configuration that is there now; re-run"
    return 1
  }
  if [[ "$hash_now" != "$hash" ]]; then
    # A restart took the note back already. Without one it is still there, and proves nothing any more.
    [[ "$loaded" != "$hash" ]] || provision::_dex_note_hash "$namespace_sso" "" || {
      provision::error "Could not take back the note on Deployment 'dex' of the configuration it runs. Restart Dex by hand, then re-run:"
      provision::error "  kubectl -n ${namespace_sso} rollout restart deployment/dex"
      return 1
    }
    return 75
  fi
  [[ "$dex_started" == false ]] || provision::_dex_note_hash "$namespace_sso" "$hash" ||
    provision::warn "Could not confirm the note on Deployment 'dex' of the configuration it runs; the next run may restart Dex once more"
  stored_now=$(provision::_dex_client_k8s_secret "$client_id" "$namespace_sso") || {
    provision::error "Could not check the secret of Dex client '${client_id}' after the wait; re-run"
    return 1
  }
  if [[ "$stored_now" != "$want_b64" ]]; then
    provision::_dex_secrets_differ "$client_id"
    return 1
  fi
  [[ -z "$new_config" ]] || provision::info "✓ Dex client '${client_id}' registered successfully"
  printf '%s\n' "$client_secret"
}

# Restart Dex unless it runs this configuration, and wait for it. A new value in the pod template causes
# the restart; the same patch takes back the note of what Dex runs. Sets the caller's dex_started to
# true when Dex was restarted and is ready.
provision::_dex_load() { # NAMESPACE_SSO HASH_OF_THE_CONFIGURATION HASH_DEX_RUNS
  local wait=120s patch
  case "$3" in
    "$2") wait=10s ;;
    no-deployment)
      provision::warn "No Deployment 'dex' in namespace '$1' to restart"
      return 0 ;;
    unknown) provision::info "Restarting Dex: its Deployment does not say which configuration it runs..." ;;
    *) provision::info "Restarting Dex to apply configuration changes..." ;;
  esac
  if [[ "$3" != "$2" ]]; then
    # shellcheck disable=SC2015  # not if-then-else: any step that fails ends in the error
    patch=$(jq -nc --arg a "$PROVISION_DEX_HASH_ANNOTATION" '{metadata: {annotations: {($a): null}},
        spec: {template: {metadata: {annotations: {"infra-skills/dex-restarted-at": (now | tostring)}}}}}') &&
      kubectl -n "$1" patch deployment dex --type=merge -p "$patch" >/dev/null || {
      provision::error "Could not confirm the restart of Dex: it may still run its previous configuration. Re-run to check it."
      provision::error "  By hand:  kubectl -n $1 rollout restart deployment/dex"
      return 1
    }
  fi
  if ! provision::deployment_ready "$1" dex "$wait"; then
    provision::warn "Dex is not ready (waited ${wait}), so it may still run an earlier configuration (kubectl -n $1 get pods -l app.kubernetes.io/name=dex)"
  elif [[ "$3" != "$2" ]]; then
    dex_started=true
  fi
}

# Restart Dex when its note does not say that it runs the configuration with this hash, the one just read,
# and note it. Returns 75 when another configuration is there after the restart: start again from that one.
# The caller keeps xtrace off.
provision::_dex_catch_up() { # NAMESPACE_SSO HASH
  local loaded dex_started=false # dex_started: set by _dex_load
  loaded=$(provision::_dex_loaded_hash "$1") || return 1
  [[ "$loaded" != "$2" && "$loaded" != no-deployment ]] || return 0
  provision::_dex_load "$1" "$2" "$loaded" || return 1
  provision::_dex_orgs_written "$1" "$2" || return
  # Without a note the next run restarts Dex.
  if ! { [[ "$dex_started" == true ]] && provision::_dex_note_hash "$1" "$2"; }; then
    provision::warn "Not noted on Deployment 'dex' which configuration it runs; the next run restarts Dex once more"
  fi
}
provision::_dex_config_now_hash() { # NAMESPACE_SSO
  local doc
  doc=$(provision::_dex_config "$1") && printf '%s\n' "$doc" | provision::_dex_config_hash
}

# For the last lines of a script that registered a client and found Dex not ready at its end.
# Usage: provision::warn_dex_not_ready [NAMESPACE_SSO]
provision::warn_dex_not_ready() {
  provision::warn "Dex is NOT ready: sign-in can fail, or Dex still runs an earlier configuration."
  provision::warn "  Look at it:  kubectl -n ${1:-sso} get pods -l app.kubernetes.io/name=dex"
  provision::warn "               kubectl -n ${1:-sso} logs deployment/dex"
}

# Make the live Dex GitHub connector admit exactly these orgs (their teams become "<org>:<team>"
# groups for Pomerium policies): the environment's own org plus DEX_GITHUB_EXTRA_ORGS, e.g. when
# another org's apps move into this environment and keep their group policies. Adds missing orgs
# AND removes ones no longer listed, so dropping an org from env.properties takes effect on the
# next identity.sh run. Restarts Dex on a change. Without one, restarts it only when its note does not
# say that it runs the configuration that is there: a run that ended between the write and the restart
# leaves that, and so does every change here, because it takes the note back and writes no new one. The
# ConfigMap is edited in place because identity.sh never reinstalls an existing Dex (the static clients
# live only there).
# Usage: provision::dex_set_github_orgs NAMESPACE_SSO ORG [ORG...]   (the first ORG is the own org)
provision::dex_set_github_orgs() { provision::without_xtrace provision::_dex_set_github_orgs "$@"; }
provision::_dex_set_github_orgs() {
  local namespace_sso="$1" rc try; shift
  [[ $# -gt 0 && -n "$1" ]] || { provision::error "dex_set_github_orgs: the environment's own org is required"; return 1; }
  for try in 1 2 3 4 5; do
    rc=0; provision::_dex_orgs_attempt "$namespace_sso" "$@" || rc=$?
    [[ "$rc" == 75 ]] || return "$rc"
    provision::info "ConfigMap 'dex-config' changed in the meantime, or the write was lost; reading it again (attempt ${try} of 5)"
  done
  provision::error "ConfigMap 'dex-config' in namespace '${namespace_sso}' keeps changing, or does not keep what is written: the Dex GitHub orgs may not be as asked, and Dex may run an older configuration. Find out what writes it, then re-run"
  return 1
}

# stdin: a Dex configuration. Prints the sorted org names of each GitHub connector, as JSON.
provision::_dex_github_orgs() {
  yq eval -o=json -I=0 '.' - | jq -ce '[(.connectors // [])[] | select(.type == "github") | [(.config.orgs // [])[].name] | sort]'
}
# stdin: a Dex configuration. Prints all of it but those orgs, as JSON to compare.
provision::_dex_config_without_orgs() {
  yq eval -o=json -I=0 '.' - | jq -ceS '(.connectors // [] | .[] | select(.type == "github") | .config.orgs) = null'
}

# One attempt of provision::dex_set_github_orgs. Returns 75 when something else changed the ConfigMap
# between the read and the end, or the write was lost. The configuration holds every client secret, so it
# stays in variables and pipes, and kubectl's message about a failed write is not shown.
provision::_dex_orgs_attempt() { # NAMESPACE_SSO ORG...
  local namespace_sso="$1" config_map version want have new_config others others_new have_new loaded doc answer hash rc
  local dex_started=false # set by _dex_load
  shift
  config_map=$(provision::_dex_config "$namespace_sso") || return 1
  # shellcheck disable=SC2015  # not if-then-else: any step that fails ends in the error
  version=$(printf '%s\n' "$config_map" | jq -er '.metadata.resourceVersion | select(. != "")') &&
    want=$(printf '%s\n' "$@" | jq -R . | jq -sc 'map(select(length > 0)) | unique') &&
    have=$(printf '%s\n' "$config_map" | provision::_dex_config_yaml | provision::_dex_github_orgs) &&
    want=$(printf '%s\n%s\n' "$have" "$want" | jq -sc '.[1] as $want | .[0] | map($want)') || {
    provision::error "Could not read the GitHub orgs or the resourceVersion of ConfigMap 'dex-config'; the Dex GitHub orgs were not changed"
    return 1
  }
  if [[ "$have" == "$want" ]]; then
    provision::info "Dex GitHub orgs already exactly: $*"
    hash=$(printf '%s\n' "$config_map" | provision::_dex_config_hash) || return 1
    provision::_dex_catch_up "$namespace_sso" "$hash"
    return
  fi
  # shellcheck disable=SC2015  # not if-then-else: any step that fails ends in the error
  new_config=$(printf '%s\n' "$config_map" | provision::_dex_config_yaml | WANT_ORGS="$(printf '%s\n' "$want" | jq -c '.[0]')" \
      yq eval '(.connectors[] | select(.type == "github") | .config.orgs) = (env(WANT_ORGS) | map({"name": .}))' - | jq -Rsc .) &&
    printf '%s\n' "$new_config" | jq -j . | provision::_dex_config_valid &&
    others=$(printf '%s\n' "$config_map" | provision::_dex_config_yaml | provision::_dex_config_without_orgs) &&
    others_new=$(printf '%s\n' "$new_config" | jq -j . | provision::_dex_config_without_orgs) &&
    have_new=$(printf '%s\n' "$new_config" | jq -j . | provision::_dex_github_orgs) &&
    [[ "$others" == "$others_new" && "$have_new" == "$want" ]] || {
    provision::error "Could not change the GitHub orgs and nothing else in the Dex configuration; the Dex GitHub orgs were not changed"
    provision::error "  Connectors that share values through YAML anchors (&name, *name) cause this. Write the values out:"
    provision::error "    kubectl -n ${namespace_sso} edit configmap dex-config"
    return 1
  }
  # Dex is about to run something else, so the note of what it runs goes first.
  loaded=$(provision::_dex_loaded_hash "$namespace_sso") || { provision::error "  The Dex GitHub orgs were not changed"; return 1; }
  if [[ "$loaded" != no-deployment && "$loaded" != unknown ]]; then
    provision::_dex_note_hash "$namespace_sso" "" || {
      provision::error "Could not take back the note on Deployment 'dex' of the configuration it runs; the Dex GitHub orgs were not changed. Re-run"
      return 1
    }
    loaded=unknown
  fi
  # The object as it was read, with its labels, annotations, other keys and resourceVersion.
  doc=$(printf '%s\n%s\n' "$config_map" "$new_config" | jq -sc --arg v "$version" \
    '.[1] as $config | .[0] | .data."config.yaml" = $config | .metadata.resourceVersion = $v') || {
    provision::error "Could not build ConfigMap 'dex-config'; the Dex GitHub orgs were not changed"
    return 1
  }
  answer=$(printf '%s\n' "$doc" | kubectl -n "$namespace_sso" replace -f - 2>&1) || {
    rc=$?
    [[ "$answer" != *"(Conflict)"* ]] || return 75
    provision::_secret_write_error "ConfigMap 'dex-config'" "$namespace_sso" "$rc" "$answer"
    provision::error "  The change may have been made all the same. Re-run: that checks the orgs and restarts Dex when it has to"
    return 1
  }
  # The live object counts, not the intended one: a write can be lost, and something else can restore the
  # old configuration before or while Dex restarts. Then this starts again from what is there now.
  hash=$(printf '%s\n' "$doc" | provision::_dex_config_hash) || return 1
  provision::_dex_orgs_written "$namespace_sso" "$hash" || return
  provision::_dex_load "$namespace_sso" "$hash" "$loaded" || return 1
  provision::_dex_orgs_written "$namespace_sso" "$hash" || return
  if [[ "$dex_started" == true || "$loaded" == "$hash" || "$loaded" == no-deployment ]]; then
    provision::info "✓ Dex GitHub connector orgs now: $*"
  else
    provision::warn "The Dex GitHub orgs are written ($*), but Dex is not known to run them yet"
  fi
}
# Whether the live Dex configuration is the one with this hash. Returns 75 when it is another one, 1
# when that could not be found out.
provision::_dex_orgs_written() { # NAMESPACE_SSO HASH
  local now
  now=$(provision::_dex_config_now_hash "$1") || {
    provision::error "Could not check that the live Dex configuration has the GitHub orgs; re-run"
    return 1
  }
  [[ "$now" == "$2" ]] || return 75
}

# --- ArgoCD credential for the Helm charts in Harbor ---------------------------
# curl config line "user = ..." for user+password, so the password never appears on argv:
#   curl -K <(provision::curl_user_cfg "$user" "$pass") URL
provision::curl_user_cfg() {
  local u="${1//\\/\\\\}" p="${2//\\/\\\\}"
  u="${u//\"/\\\"}"; p="${p//\"/\\\"}"
  printf 'user = "%s:%s"\n' "$u" "$p"
}

# App charts live in Harbor's library project (oci://<harbor-host>/library/charts). Once that
# project is private (harbor.sh), ArgoCD needs a repository credential: the Secret
# repo-harbor-charts (type helm, OCI) with the pull-only robot that harbor.sh keeps in
# <harbor-ns>/harbor-node-pull. Called by harbor.sh and argocd.sh; idempotent.
# Usage: provision::argocd_harbor_charts_repo HARBOR_HOST [ARGOCD_NS] [HARBOR_NS]
# Returns 2 (and changes nothing) when the API server says that the ArgoCD namespace or the robot
# Secret is not there, 1 after an error when one cannot be read or the credential cannot be written.
provision::argocd_harbor_charts_repo() { provision::without_xtrace provision::_argocd_harbor_charts_repo "$@"; }
provision::_argocd_harbor_charts_repo() {
  local harbor_host="$1" argocd_ns="${2:-${NAMESPACE_ARGOCD:-argocd}}" harbor_ns="${3:-harbor}" found robot doc answer rc=0
  [[ -n "$harbor_host" ]] || { provision::error "argocd_harbor_charts_repo: HARBOR_HOST is required"; return 1; }
  found=$(provision::_read_live "Namespace ${argocd_ns}" get ns "$argocd_ns" -o name) || return 1
  [[ -n "$found" ]] || return 2
  robot=$(provision::_read_secret "$harbor_ns" harbor-node-pull username password) || return 1
  [[ -n "$robot" ]] || return 2
  # The password stays in pipes and shell variables, not argv (readable by any local user in ps).
  doc=$(printf '%s' "$robot" | jq -c --arg ns "$argocd_ns" --arg url "${harbor_host}/library/charts" '{
    apiVersion: "v1", kind: "Secret",
    metadata: {name: "repo-harbor-charts", namespace: $ns,
               labels: {"argocd.argoproj.io/secret-type": "repository"}},
    stringData: {type: "helm", name: "harbor-charts", url: $url, enableOCI: "true",
                 username: .username, password: .password}
  }') || { provision::error "Could not build Secret 'repo-harbor-charts'"; return 1; }
  answer=$(printf '%s\n' "$doc" | kubectl apply -f - 2>&1) || rc=$?
  [[ "$rc" == 0 ]] || { provision::_secret_write_error "Secret 'repo-harbor-charts'" "$argocd_ns" "$rc" "$answer"; return 1; }
}

# --- Pomerium route management ------------------------------------------------
# Manage routes in env-specific pomerium-routes.yaml file
# This ensures routes persist and can be version-controlled

# Get the path to the environment-specific pomerium-routes.yaml file
provision::pomerium_routes_file() {
  if [[ -z "${ENV_NAME:-}" ]]; then
    provision::error "ENV_NAME not set - cannot determine routes file path"
    return 1
  fi
  local envs_root
  envs_root=$(provision::envs_root)
  echo "${envs_root}/${ENV_NAME}/pomerium-routes.yaml"
}

# --- Private temp files --------------------------------------------------------
# Two ways to hold content that must not outlive the script, or be seen by anyone else:
#   * provision::_with_private_file: a file without a name. It is opened, then unlinked, and only
#     then written, so there is nothing to clean up after any end of the script, SIGKILL included.
#     For everything that holds a resolved secret.
#   * provision::_guard_add / _guard_drop: a file that needs a path (yq -i, a rename) is removed on
#     EXIT, INT, TERM and HUP. The traps the caller had are put back, and still run. Between the two
#     calls a signal also ends the shell, so that nothing after it is applied: without a trap, bash
#     ignores an INT sent to it alone while it waits for a command.

# Run COMMAND with a new private file open on the descriptors of SLOT. Each read descriptor is for
# one read (/dev/fd/N shares its offset on macOS). The slots differ, so that calls can nest.
# Usage: provision::_with_private_file a|b|c COMMAND [args...]
#   a: write 3, read 4     b: write 5, read 6     c: write 7, read 8 and 9
provision::_with_private_file() {
  local _slot="$1" _file _rc=0
  shift
  _file=$(umask 077; mktemp "${TMPDIR:-/tmp}/provision-private.XXXXXX") || {
    provision::error "Cannot create a temp file in ${TMPDIR:-/tmp}"
    return 1
  }
  # shellcheck disable=SC2094  # written first, then read, by whoever runs COMMAND
  case "$_slot" in
    a) provision::_on_unlinked_file "$_file" "$@" 3>"$_file" 4<"$_file" || _rc=$? ;;
    b) provision::_on_unlinked_file "$_file" "$@" 5>"$_file" 6<"$_file" || _rc=$? ;;
    c) provision::_on_unlinked_file "$_file" "$@" 7>"$_file" 8<"$_file" 9<"$_file" || _rc=$? ;;
    *) provision::error "_with_private_file: unknown slot ${_slot}"; _rc=1 ;;
  esac
  rm -f "$_file"   # only still there when it could not be opened
  return "$_rc"
}
provision::_on_unlinked_file() {
  rm -f "$1" || return 1
  [[ ! -e "$1" ]] || return 1
  shift
  "$@"
}

PROVISION_GUARD_PATHS=()
PROVISION_GUARD_LEVEL=""
PROVISION_GUARD_TRAPS=""
PROVISION_GUARD_EXIT=""

# Remove PATH when the shell ends, by EXIT or a signal, until provision::_guard_drop. An empty PATH
# guards against the signals alone (provision::_guarded). The first call saves the caller's traps,
# the last drop puts them back. A signal the caller ignores stays ignored. bash runs a trap when the
# command it waits for has ended. Not for use inside $(...): bash 3.2 shows the parent's traps there
# as if they were the subshell's.
# Usage: provision::_guard_add PATH
provision::_guard_add() {
  local sig status saved
  if [[ "$PROVISION_GUARD_LEVEL" != "$BASH_SUBSHELL" || ${#PROVISION_GUARD_PATHS[@]} -eq 0 ]]; then
    PROVISION_GUARD_PATHS=()
    PROVISION_GUARD_LEVEL="$BASH_SUBSHELL"
    # In a ( ) subshell newer bash lists the parent's traps, which are not active there, until the
    # first change of a trap. This one changes nothing (KILL cannot be trapped).
    trap - KILL
    PROVISION_GUARD_EXIT=$(trap -p EXIT)
    PROVISION_GUARD_TRAPS="${PROVISION_GUARD_EXIT:-trap - EXIT}"
    PROVISION_GUARD_PATHS=("$1")
    trap provision::_guard_on_exit EXIT
    for sig in INT:130 TERM:143 HUP:129; do
      status="${sig#*:}" sig="${sig%:*}"
      saved=$(trap -p "$sig")
      [[ "$saved" != "trap -- '' "* ]] || continue
      PROVISION_GUARD_TRAPS+=$'\n'"${saved:-trap - $sig}"
      # shellcheck disable=SC2064  # the signal's name is fixed now
      trap "provision::_guard_on_signal $sig $status" "$sig"
    done
    return 0
  fi
  PROVISION_GUARD_PATHS+=("$1")
}

# Remove PATH now and stop guarding it (once: calls nest).
# Usage: provision::_guard_drop PATH
provision::_guard_drop() {
  local p found=0
  local -a keep=()
  [[ -z "$1" ]] || rm -f "$1"
  for p in ${PROVISION_GUARD_PATHS[@]+"${PROVISION_GUARD_PATHS[@]}"}; do
    if [[ "$found" == 0 && "$p" == "$1" ]]; then found=1; else keep+=("$p"); fi
  done
  PROVISION_GUARD_PATHS=(${keep[@]+"${keep[@]}"})
  if (( ${#PROVISION_GUARD_PATHS[@]} == 0 )) && [[ -n "$PROVISION_GUARD_TRAPS" ]]; then
    eval "$PROVISION_GUARD_TRAPS"
    PROVISION_GUARD_TRAPS=""
  fi
  return 0
}

provision::_guard_clean() {
  local p
  for p in ${PROVISION_GUARD_PATHS[@]+"${PROVISION_GUARD_PATHS[@]}"}; do
    [[ -z "$p" ]] || rm -f "$p"
  done
  PROVISION_GUARD_PATHS=()
}

# Run COMMAND so that INT, TERM or HUP ends the shell before the next command of it.
# Usage: provision::_guarded COMMAND [args...]
provision::_guarded() {
  local _rc=0
  provision::_guard_add ''
  "$@" || _rc=$?
  provision::_guard_drop ''
  return "$_rc"
}
provision::_return() { return "$1"; }

# EXIT: clean up, then run the caller's own EXIT command with the exit status it would have seen.
provision::_guard_on_exit() {
  local _rc=$?
  provision::_guard_clean
  [[ -n "$PROVISION_GUARD_EXIT" ]] || return 0
  eval "set -- $PROVISION_GUARD_EXIT"   # trap -- '<command>' EXIT
  if provision::_return "$_rc"; then eval "$3"; else eval "$3"; fi
}

# A signal: clean up, put the caller's traps back, then run the caller's own trap here (sent again
# from inside a trap, INT does not reach it in bash 3.2), or without one take the default action.
# Whatever the caller's trap does, this shell ends: what was interrupted must not go on. So that
# trap runs in a function and a loop of its own, where a `return` or `break` in it stops.
# Usage: provision::_guard_on_signal SIGNAL EXIT_STATUS
provision::_guard_on_signal() {
  local _cmd
  provision::_guard_clean
  eval "$PROVISION_GUARD_TRAPS"
  PROVISION_GUARD_TRAPS=""
  _cmd=$(trap -p "$1")
  if [[ -n "$_cmd" ]]; then
    eval "set -- $1 $2 ${_cmd#trap -- }"   # trap -- '<command>' SIG<signal>
    # shellcheck disable=SC2043  # one pass on purpose
    for _cmd in once; do provision::_run_trap "$3" || true; done
  else
    # To this shell, which may be a subshell, where $$ is the parent.
    # shellcheck disable=SC2016  # expanded by that sh
    kill -s "$1" "$(exec sh -c 'echo $PPID')"
  fi
  exit "$2"
}
provision::_run_trap() { eval "$1"; }

# --- Secret references in route headers (INFRA-263) ---------------------------
# A header value under set_request_headers or set_response_headers of a route may hold
#   ${secret:<file>:<key>}
# meaning: key <key> of the Secret manifest envs/<env>/secrets.sops/<file> (stringData, or data
# base64-decoded), decrypted with sops when the routes are pushed to Pomerium. The routes file
# keeps the reference. A value never goes on a command line, into the environment, into a shell
# variable, into a file with a name or into a message: it moves through pipes and private files
# (provision::_with_private_file), with xtrace off and the stderr of jq/yq/sops/helm withheld.
# Fail closed: a reference that cannot be resolved (no file, a file outside secrets.sops, no key,
# empty or multi-line value, malformed, or outside a header value) is an error, and routes that
# still contain "${secret:" are never handed on. References are looked for in the decoded YAML
# scalars, not in the text of the file, where quoting can spell one in many ways.
# shellcheck disable=SC2016  # a jq program: its $ are jq variables
PROVISION_ROUTE_SECRET_JQ='
  def mark: "\\$\\{secret:";
  def ref: "\\$\\{secret:(?<f>[A-Za-z0-9][A-Za-z0-9._-]*\\.ya?ml):(?<k>[A-Za-z0-9._-]+)\\}";
  def header_value($p): ($p | length) == 5 and $p[0] == "config" and $p[1] == "routes"
    and ($p[2] | type) == "number"
    and ($p[3] == "set_request_headers" or $p[3] == "set_response_headers")
    and ($p[4] | type) == "string";
  def where($p): $p | map(tostring) | join(".");
  def docs: map(select(. != null));
'

# What ROUTES_FILE says about secret references, one per line, tab-separated: "ref <file> <key>",
# or "bad <why>" for one that is refused. Nothing for a file without references. Returns 1, with
# an error, when the file cannot be read or parsed, or holds references next to YAML that yq and Helm
# read differently (a merge key, for one). Without references such a file stays as good as it was.
# Usage: provision::_pomerium_routes_facts ROUTES_FILE
provision::_pomerium_routes_facts() (
  set +ex
  set -o pipefail
  local src="$1" tags tag odd
  if ! tags=$(yq eval '[... | tag] | unique | .[]' "$src" 2>/dev/null); then
    provision::error "$src: cannot be read or parsed as YAML"
    return 1
  fi
  # Only what yq and Helm read alike is taken. Helm decodes a !!binary scalar, yq does not.
  while IFS= read -r tag; do
    case "$tag" in
      ''|---|'!!map'|'!!seq'|'!!str'|'!!int'|'!!float'|'!!bool'|'!!null'|'!!timestamp'|'!!merge') ;;
      *) provision::error "$src: holds a YAML tag that is not supported here (such as !!binary)"; return 1 ;;
    esac
  done <<<"$tags"
  # With references the file goes through yq to Helm, not to Helm as it is. Looked for in the YAML as
  # it is written: once expanded, a merge key can have replaced a header, and its reference.
  if ! odd=$(yq eval 'select([... | select(tag == "!!str") | select(test("\$\{secret:"))] | length > 0)
      | "merge " + ([... | select(. == "<<")] | length > 0 | to_string)
        + " plain " + ([... | select(style == "") | select((. | to_string)
            | test("^([yYnN]|[yY]es|YES|[nN]o|NO|[oO]n|ON|[oO]ff|OFF|[-+]?0[0-9_]+)$"))] | length > 0 | to_string)
      ' "$src" 2>/dev/null); then
    provision::error "$src: cannot be read for secret references"
    return 1
  fi
  case "$odd" in
    *"merge true"*)
      provision::error "$src: holds a YAML merge key (<<) next to secret references. It can replace a header that is written out, also with the secret of another route: write the headers out in each route"
      return 1 ;;
    *"plain true"*)
      provision::error "$src: holds, next to secret references, an unquoted yes/no/on/off/y/n or a number with a leading zero. yq and Helm read these differently: write true or false, or quote the value"
      return 1 ;;
  esac
  if ! yq -o=json -I=0 'explode(.)' "$src" 2>/dev/null | jq -rs "$PROVISION_ROUTE_SECRET_JQ"'
      docs as $docs
      | if ($docs | length) > 1 then ["bad", "more than one YAML document"] | @tsv
        else ($docs[0] // {})
          | (paths(type == "string") as $p | getpath($p) as $v | select($v | test(mark))
              | if header_value($p) | not then ["bad", "\(where($p)): a secret reference outside a header value"]
                elif ($v | gsub(ref; "") | test(mark)) then ["bad", "\(where($p)): a malformed secret reference"]
                else $v | match(ref; "g") | ["ref"] + (.captures | map(.string)) end),
            (.. | objects | keys[] | select(test(mark)) | ["bad", "a secret reference in a key"])
          | @tsv end' 2>/dev/null | sort -u; then
    provision::error "$src: cannot be read for secret references"
    return 1
  fi
)

# Whether ROUTES_FILE holds secret references (malformed ones included).
# Usage: provision::pomerium_routes_has_refs ROUTES_FILE   -> 0 yes, 1 no, 2 cannot be read or parsed
provision::pomerium_routes_has_refs() {
  local facts
  facts=$(provision::_pomerium_routes_facts "$1") || return 2
  [[ -n "$facts" ]]
}

# The real path of NAME in directory DIR, symlinks resolved.
# Usage: provision::_file_within DIR NAME   -> echoes it; 1: no such file, 2: it is outside DIR
provision::_file_within() {
  local dir="$1" real root real_dir
  [[ -e "$dir/$2" ]] || return 1
  root=$(CDPATH='' cd -P -- "$dir" 2>/dev/null && pwd -P) || return 1
  real=$(provision::_resolve_symlinks "$dir/$2") || return 1
  real_dir=$(CDPATH='' cd -P -- "$(dirname "$real")" 2>/dev/null && pwd -P) || return 1
  case "$real_dir/" in
    "${root%/}/"*) ;;
    *) return 2 ;;
  esac
  real="${real_dir%/}/$(basename "$real")"
  [[ -f "$real" ]] || return 1
  printf '%s\n' "$real"
}

# Write ROUTES_FILE to stdout as one JSON document with every secret reference resolved: Helm
# values for the Pomerium chart. The output holds secrets: send it to a private file and use that
# only when this returned 0. The message of a failure names the file and key, never a value.
# Usage: provision::pomerium_routes_resolve ROUTES_FILE >&3
provision::pomerium_routes_resolve() (
  set +ex
  set -o pipefail
  provision::_with_private_file c provision::_pomerium_routes_resolve "$1"
)
provision::_pomerium_routes_resolve() {
  local src="$1" facts refs line f k rc real state sops_dir
  local -a spec=()
  facts=$(provision::_pomerium_routes_facts "$src") || return 1
  line=$(sed -n $'s/^bad\t//p' <<<"$facts")
  if [[ -n "$line" ]]; then
    while IFS= read -r line; do provision::error "$src: $line"; done <<<"$line"
    # shellcheck disable=SC2016  # the reference syntax, shown literally
    provision::error "$src: "'use ${secret:<file>.yaml:<key>} as (part of) a set_request_headers/set_response_headers value'
    return 1
  fi
  refs=$(sed -n $'s/^ref\t//p' <<<"$facts")

  # Each file is decrypted once; its keys go to the private file as {"<file>:<key>": {f, k, state, value}}.
  sops_dir="$(provision::envs_root)/${ENV_NAME:?ENV_NAME not set}/secrets.sops"
  printf '{}\n' >&7 || { provision::error "$src: cannot write a temp file"; return 1; }
  while IFS= read -r f; do
    [[ -n "$f" ]] || continue
    k=$(awk -F'\t' -v f="$f" '$1 == f { print $2; exit }' <<<"$refs")
    rc=0
    real=$(provision::_file_within "$sops_dir" "$f") || rc=$?
    case "$rc" in
      0) ;;
      2) provision::error "$src: \${secret:${f}:${k}}: ${sops_dir}/${f} is a link to a file outside that directory"; return 1 ;;
      *) provision::error "$src: \${secret:${f}:${k}}: ${sops_dir}/${f} does not exist"; return 1 ;;
    esac
    command -v sops >/dev/null 2>&1 || { provision::error "$src: \${secret:${f}:${k}}: sops is not installed"; return 1; }
    if ! sops -d "$real" 2>/dev/null </dev/null | yq -o=json '.' 2>/dev/null |
        jq -cs "$PROVISION_ROUTE_SECRET_JQ"'
          (docs[0] // {}) as $d
          | [$refs | split("\n")[] | split("\t") | select(.[0] == $f) | .[1]] | unique
          | map(. as $k
              | (if ($d | type) != "object" then null
                 elif ($d.stringData // {} | has($k)) then $d.stringData[$k]
                 else ($d.data // {})[$k] | if type == "string" then (try @base64d catch false) else . end end) as $v
              | (if $v == null then "missing"
                 elif ($v | type) != "string" or $v == "" or ($v | test("[[:cntrl:]]|\ufffd")) then "invalid"
                 else "ok" end) as $state
              | {key: "\($f):\($k)", value: {f: $f, k: $k, state: $state, value: (if $state == "ok" then $v else null end)}})
          | from_entries' --arg f "$f" --arg refs "$refs" 2>/dev/null >&7; then
      provision::error "$src: \${secret:${f}:${k}}: sops could not decrypt ${sops_dir}/${f}, or it is not a Secret manifest (age key? tools/sops/decrypt.sh shows why)"
      return 1
    fi
  done <<<"$(cut -f1 <<<"$refs" | sort -u)"

  if ! state=$(jq -rs 'add | [.[] | select(.state != "ok")][0] // empty | [.f, .k, .state] | @tsv' <&8 2>/dev/null); then
    provision::error "$src: the secret references could not be resolved"
    return 1
  fi
  if [[ -n "$state" ]]; then
    IFS=$'\t' read -r f k state <<<"$state"
    if [[ "$state" == missing ]]; then
      provision::error "$src: \${secret:${f}:${k}}: no key '${k}' in ${sops_dir}/${f} (stringData or data)"
    else
      provision::error "$src: \${secret:${f}:${k}}: the value of '${k}' in ${sops_dir}/${f} is empty, not a string or not one line"
    fi
    return 1
  fi

  # A merge key gets this far only without references. By default yq lets it replace a header that is
  # written out before it; YAML, and so Pomerium, does not.
  if grep -q '<<' "$src"; then spec=(--yaml-fix-merge-anchor-to-spec); fi
  # Nothing that still looks like a reference is ever handed on.
  if ! yq ${spec[@]+"${spec[@]}"} -o=json 'explode(.)' "$src" 2>/dev/null |
      jq -cs --slurpfile m /dev/fd/9 "$PROVISION_ROUTE_SECRET_JQ"'
        ($m | add) as $m
        | (docs[0] // {})
        | reduce (paths(type == "string") | select(header_value(.))) as $p (.;
            setpath($p; getpath($p) | gsub(ref; $m["\(.f):\(.k)"].value // error("unresolved"))))
        | if any(.. | strings, (objects | keys[]); test(mark)) then error("reference left") else . end' 2>/dev/null; then
    provision::error "$src: could not be converted with yq, or a secret reference is left after resolving - refusing to use it"
    return 1
  fi
}

# --- Helm for the Pomerium release --------------------------------------------
# The values of the release hold the route headers and the identity credentials, and Helm quotes
# values in its errors, escaped in ways no search for the value catches. So Helm's output is never
# shown: an error is reported with its exit status and what kind it was, in our own words.

# Upgrade the Pomerium release with the routes of SOURCE as values. In this order, all of it on one
# private copy of the values, so that what was checked is what is compared and applied:
#   1. read SOURCE, resolve its secret references; a failure stops here, nothing is written;
#   2. if-changed: stop when the upgrade would change nothing, and also, with an error, when that
#      could not be found out (_pomerium_upgrade_compare);
#   3. note on the live Secret that a restart is owed;
#   4. run Helm. The values reach it on stdin (--values -) when they hold resolved references or
#      come from the release, so no file is left when the script is killed while Helm waits;
#   5. note it again, also after a failure: Helm may have created the Secret in step 4. The bundled
#      chart puts the note on the Secret itself, so there it survives an interruption before this
#      step; with a chart of the envs repo that does not, --force is needed after one.
# The caller restarts Pomerium afterwards: provision::pomerium_restart.
# Usage: provision::pomerium_upgrade always|if-changed SOURCE NAMESPACE_SSO HELM_UPGRADE_ARG...
#   SOURCE: a routes file; "release" for the route-level values the release has now; "" for none
# Of several values files the last one wins in Helm, so SOURCE comes first: a --values of the caller
# (identity.sh: the credentials) wins over it, in the comparison as in the upgrade. Pomerium's
# credentials in SOURCE itself are left out, with a warning: the live ones stay.
# Returns 0 upgraded, 1 failed (an error says what, with "nothing applied" when that is certain),
# 2 nothing to change.
provision::pomerium_upgrade() {
  provision::without_xtrace provision::_guarded \
    provision::_with_private_file c provision::_pomerium_upgrade "$@"
}
provision::_pomerium_upgrade() {
  local mode="$1" src="$2" ns="$3" rc=0 creds
  local -a values=(--values -)
  shift 3
  case "$src" in
    '') printf '{}\n' >&7 || return 1 ;;
    release) provision::_with_private_file a provision::_pomerium_release_values "$ns" || return 1 ;;
    *)
      provision::pomerium_routes_has_refs "$src" || rc=$?
      if (( rc <= 1 )); then
        creds=$(provision::_pomerium_routes_credentials "$src") || rc=2
        if [[ -n "$creds" ]]; then
          provision::warn "$src: holds ${creds}. Credentials do not belong in a routes file: they are left out, the live ones stay"
        fi
      fi
      case "$rc:${creds:+credentials}" in
        0:*|1:credentials)
          ( set -o pipefail
            provision::pomerium_routes_resolve "$src" | jq -c "del($PROVISION_POMERIUM_CREDENTIALS)" ) >&7 ||
            { provision::error "$src: nothing applied"; return 1; }
          [[ "$rc" != 0 ]] || provision::info "Secret references in header values resolved from secrets.sops (values not shown)" ;;
        1:) values=(--values "$src") ;;
        *) provision::error "$src: nothing applied"; return 1 ;;
      esac ;;
  esac
  # SOURCE before the first values file of the caller.
  local -a helm_args=()
  while (( $# > 0 )) && [[ "$1" != --values ]]; do helm_args+=("$1"); shift; done
  set -- "${helm_args[@]}" ${values[@]+"${values[@]}"} "$@"
  if [[ "$mode" == if-changed ]]; then
    rc=0
    provision::_pomerium_upgrade_compare "$ns" "$@" <&8 2>/dev/null || rc=$?
    case "$rc" in
      0) return 2 ;;
      1) ;;
      *)
        provision::error "Could not compare the routes with what is live in ${ns}: a call to Helm or kubectl failed, or its output could not be read - nothing applied"
        provision::error "Rerun; if this stays, --force upgrades and restarts without comparing, and says more when Helm fails"
        return 1 ;;
    esac
  fi
  if ! provision::pomerium_restart_owed "$ns"; then
    provision::error "Cannot read or annotate ${ns}/pomerium-config - nothing applied"
    return 1
  fi
  rc=0
  provision::_helm_quiet "$@" <&9 || rc=1
  provision::pomerium_restart_owed "$ns" ||
    provision::warn "Cannot annotate ${ns}/pomerium-config - if Pomerium is not restarted now, rerun tools/k3s/apply-pomerium-routes.sh with --force"
  if (( rc != 0 )); then
    provision::error "${ns}/pomerium-config may have changed already, and Pomerium reads it when it next starts. Rerun once the cause is fixed"
  fi
  return "$rc"
}

# Which of Pomerium's credentials a routes file holds, as a list for a message. Prints no value.
PROVISION_POMERIUM_CREDENTIALS='.config.idpClientSecret, .config.cookieSecret, .config.sharedSecret'
provision::_pomerium_routes_credentials() ( # ROUTES_FILE
  set -o pipefail
  yq -o=json -I=0 'explode(.)' "$1" 2>/dev/null |
    jq -rs "(.[0] // {}) | [paths] as \$p | [path($PROVISION_POMERIUM_CREDENTIALS)] | map(select(. as \$c | \$p | index([\$c])))
      | map(join(\".\")) | join(\", \")" 2>/dev/null
)

# The route-level values of the release, for provision::_pomerium_upgrade (writes to 7, reads 8).
# A release that cannot be read is an error, not a release without routes.
provision::_pomerium_release_values() {
  local ns="$1" state
  if ! helm get values pomerium -n "$ns" -o json >&3 2>/dev/null ||
     ! jq -cn 'input | {config: (.config // {} | {routes, runtimeFlags, mcpAllowedClientIdDomains}
         | with_entries(select(.value != null)))}' <&4 >&7 2>/dev/null ||
     ! state=$(jq -r "$PROVISION_ROUTE_SECRET_JQ"'
         if any(.. | strings, (objects | keys[]); test(mark)) then "unresolved"
         elif (.config.routes // []) == [] then "none" else "ok" end' <&8 2>/dev/null); then
    provision::error "Cannot read the live routes from the Helm release pomerium in ${ns} - nothing applied"
    return 1
  fi
  case "$state" in
    ok) ;;
    none) provision::warn "The Helm release pomerium has no routes; the rendered config has none either" ;;
    *)
      provision::error "The live routes of the Helm release pomerium hold an unresolved secret reference - nothing applied"
      return 1 ;;
  esac
}

# Whether the upgrade would change nothing: the release is deployed, what Helm would apply is what
# it has applied, the live config.yaml is the rendered one, no restart is owed, and the live
# Deployment has the images of the manifest and has finished its rollout. No release, Secret or
# Deployment is a difference. The values come on stdin; what can hold a secret stays in pipes.
# Usage: provision::_pomerium_upgrade_compare NAMESPACE_SSO HELM_UPGRADE_ARG... <values
# Returns 0 nothing would change, 1 something would, 2 a command failed, so it is not known
provision::_pomerium_upgrade_compare() (
  set +e; set -o pipefail
  ns="$1"
  shift
  # Without a deployed release there is no manifest to ask for.
  state=$(provision::helm_releases -n "$ns" |
    jq -er '[.[] | select(.name == "pomerium") | .status][0] // "none"') || exit 2
  [[ "$state" == deployed ]] || exit 1
  { helm "$@" --dry-run=client -o json | jq -er .manifest | provision::_pomerium_manifest_docs &&
      helm get manifest pomerium -n "$ns" | provision::_pomerium_manifest_docs &&
      provision::_pomerium_live_config "$ns" &&
      kubectl -n "$ns" get deploy pomerium-proxy --ignore-not-found -o json | jq -cs .; } |
    jq -se 'def images: .spec.template.spec.containers | map({name, image});
      if length != 4 then error("incomplete") else . as [$new, $applied, $live, $deploys]
        | def doc($kind; $name): $new[] | select(.kind == $kind and .metadata.name == $name);
          $new == $applied
          and ($live.pending | not)
          and $live.config != null
          and [doc("Secret"; "pomerium-config") | .stringData["config.yaml"]] == [$live.config]
          and [doc("Deployment"; "pomerium-proxy") | images] == [$deploys[] | images]
          and ($deploys | length == 1)
          and ($deploys[0] | . as $deploy
            | .status.observedGeneration >= .metadata.generation
              and (.status | [.replicas, .updatedReplicas, .availableReplicas] | map(. // 0)
                   | all(. == $deploy.spec.replicas))) end' >/dev/null
  st=("${PIPESTATUS[@]}")
  (( st[0] == 0 && st[1] <= 1 )) || exit 2
  exit "${st[1]}"
)
# A Helm manifest as one JSON array, the text of config.yaml parsed.
provision::_pomerium_manifest_docs() {
  yq -o=json -I=0 '(select(.kind == "Secret" and .metadata.name == "pomerium-config")
      | .stringData["config.yaml"]) |= from_yaml' | jq -cs 'map(select(. != null))'
}

# Run Helm, show none of its output: an error can quote the values. After a failure say what kind it may
# be: each line is fixed text.
# Usage: provision::_helm_quiet HELM_ARG...
provision::_helm_quiet() {
  local rc=0 a prev="" release="" ns=""
  for a in "$@"; do
    case "$prev" in
      -n|--namespace) ns="$a" ;;
      *) [[ -n "$release" || "$a" == upgrade || "$a" == -* ]] || release="$a" ;;
    esac
    prev="$a"
  done
  # shellcheck disable=SC2015  # both branches only take Helm's status
  helm "$@" 2>&1 | awk '
    { l = tolower($0) }
    l !~ /error|failed/ { next }
    l ~ /timed out|deadline exceeded|not ready/ { h["the resources were not ready within the timeout"] }
    l ~ /another operation/ { h["another Helm operation on the release is in progress, or was interrupted"] }
    l ~ /unreachable|connection refused|no such host|i\/o timeout/ { h["the cluster could not be reached"] }
    l ~ /forbidden|unauthorized/ { h["the cluster refused the request (permissions)"] }
    l ~ /invalid ownership metadata/ { h["an object that the chart creates exists already and was not made by this release"] }
    l ~ /conflict/ { h["a field conflict with another manager of the resource"] }
    l ~ /template|execution error|unmarshal|parse/ { h["the chart or its values could not be rendered"] }
    END { for (x in h) print "[provision:error]   Likely cause, from words in the output of Helm: " x }' >&2 && rc=${PIPESTATUS[0]} || rc=${PIPESTATUS[0]}
  if (( rc != 0 )); then
    provision::error "Helm failed (exit ${rc}). Its output is withheld, since it can quote the values, credentials among them."
    provision::error "State of the release: helm status ${release}${ns:+ -n $ns}; rendering alone: helm template with the same chart and dummy values"
  fi
  return "$rc"
}

# --- The restart Pomerium is owed ----------------------------------------------
# Pomerium reads pomerium-config only when it starts, so a new Secret needs a restart. The Secret
# carries this annotation from the moment it changes until the rollout has finished. Equal content
# without it is live; with it, a rerun after a failed restart restarts again. It holds no hash.
PROVISION_POMERIUM_PENDING='infra-skills/restart-pending'

# Note on the live pomerium-config that a restart is owed (nothing when there is no such Secret).
# Usage: provision::pomerium_restart_owed NAMESPACE_SSO
provision::pomerium_restart_owed() {
  local found
  found=$(kubectl -n "$1" get secret pomerium-config --ignore-not-found -o name 2>/dev/null) || return 1
  [[ -n "$found" ]] || return 0
  kubectl -n "$1" annotate secret pomerium-config "${PROVISION_POMERIUM_PENDING}=true" --overwrite >/dev/null 2>&1
}

# Take that note back. A failure only costs one more restart at the next run.
# Usage: provision::pomerium_restart_done NAMESPACE_SSO
provision::pomerium_restart_done() {
  kubectl -n "$1" annotate secret pomerium-config "${PROVISION_POMERIUM_PENDING}-" >/dev/null 2>&1 ||
    provision::warn "Could not clear ${PROVISION_POMERIUM_PENDING} on ${1}/pomerium-config; the next run restarts Pomerium once more"
  return 0
}

# Restart Pomerium, wait until the rollout has finished, and only then take that note back.
# Usage: provision::pomerium_restart NAMESPACE_SSO [DEPLOYMENT=pomerium-proxy]
# Returns 1 when the restart was refused, 2 when the rollout is not known to have finished (the 60 s
# ran out, or its status could not be read): still owed in both cases.
provision::pomerium_restart() {
  local ns="$1" deploy="${2:-pomerium-proxy}"
  kubectl -n "$ns" rollout restart "deployment/${deploy}" >/dev/null 2>&1 || return 1
  kubectl -n "$ns" rollout status "deployment/${deploy}" --timeout=60s >/dev/null 2>&1 || return 2
  provision::pomerium_restart_done "$ns"
}

# How many routes the live pomerium-config has, for a message.
# Usage: provision::pomerium_route_count NAMESPACE_SSO   -> echoes a number, or "unknown (...)"
provision::pomerium_route_count() (
  set +ex
  set -o pipefail
  provision::_pomerium_live_config "$1" | jq -er '.config.routes // [] | length' 2>/dev/null ||
    echo "unknown (${1}/pomerium-config could not be read)"
)

# Write the live pomerium-config to stdout as {"pending": bool, "config": <config.yaml, or null
# without a Secret>}. Holds credentials: only for a private file or a pipe.
# Usage: provision::_pomerium_live_config NAMESPACE_SSO   -> 1: cannot be read, 2: cannot be decoded
provision::_pomerium_live_config() (
  set +ex
  kubectl -n "$1" get secret pomerium-config --ignore-not-found -o json 2>/dev/null |
    jq -cs --arg a "$PROVISION_POMERIUM_PENDING" '(.[0] // {})
      | {pending: (.metadata.annotations // {} | has($a)),
         yaml: ((.data["config.yaml"] // "" | @base64d) as $y | if $y == "" then "null" else $y end)}' 2>/dev/null |
    yq -p=json -o=json -I=0 '.config = (.yaml | from_yaml) | del(.yaml)' 2>/dev/null
  # shellcheck disable=SC2034  # read below
  local st=("${PIPESTATUS[@]}")
  (( st[0] == 0 )) || return 1
  (( st[1] == 0 && st[2] == 0 )) || return 2
)

# Bring the routes of ROUTES_FILE into the pomerium-config secret (the other settings of the live
# config.yaml stay) and restart Pomerium. When the live config already has these routes, compared
# after the secret references are resolved, and no restart is owed, nothing is written or
# restarted. Returns 1 when the secret could not be read or written, or the restart failed or did not
# finish, so a caller can leave its routes file alone and retry. A reference that cannot be resolved
# returns 1 before any call to the cluster.
# Usage: provision::pomerium_reload_routes [NAMESPACE_SSO] [ROUTES_FILE] [LABEL]
#   LABEL: what the log line names (default ROUTES_FILE), for a caller that passes a staged copy
provision::pomerium_reload_routes() {
  local namespace_sso="${1:-sso}" routes_file="${2:-}" label="${3:-}"

  if [[ -z "$routes_file" ]]; then
    if ! routes_file=$(provision::pomerium_routes_file); then
      return 1
    fi
  fi
  [[ -n "$label" ]] || label="$routes_file"

  if [[ ! -f "$routes_file" ]]; then
    provision::warn "Routes file not found: $routes_file - skipping reload"
    return 0
  fi
  provision::without_xtrace provision::_guarded \
    provision::_with_private_file a provision::_with_private_file b provision::_with_private_file c \
    provision::_pomerium_reload "$namespace_sso" "$routes_file" "$label"
}

# provision::pomerium_reload_routes with its private files: a the resolved routes, b the live
# config, c the new config and whether it differs.
# Usage: provision::_pomerium_reload NAMESPACE_SSO ROUTES_FILE LABEL
provision::_pomerium_reload() {
  local namespace_sso="$1" routes_file="$2" label="$3" rc=0 same

  if ! provision::pomerium_routes_resolve "$routes_file" >&3; then
    provision::error "The routes of $label could not be read or a secret reference not resolved - Pomerium not reloaded"
    return 1
  fi

  # A failed read is an error, not an absent secret: a routes-only config.yaml would drop every
  # other setting of the live one.
  provision::_pomerium_live_config "$namespace_sso" >&5 || rc=$?
  case "$rc" in
    0) ;;
    1) provision::error "Failed to read secret ${namespace_sso}/pomerium-config - Pomerium not reloaded"; return 1 ;;
    *) provision::error "Failed to decode config.yaml of ${namespace_sso}/pomerium-config - Pomerium not reloaded"; return 1 ;;
  esac

  if ! jq -cn --slurpfile want /dev/fd/4 --slurpfile live /dev/fd/6 '
      ($want[0].config // {}) as $w | $live[0] as $l | ($w.routes // []) as $r
      | {same: ($l.config != null and ($l.pending | not) and ($l.config.routes // []) == $r),
         config: (if $l.config == null then $w else $l.config + {routes: $r} end)}' 2>/dev/null |
      yq -p=json -o=json -I=0 '.config |= ((... style="") | to_yaml)' >&7 2>/dev/null ||
     ! same=$(jq -r .same <&8 2>/dev/null) || [[ "$same" != true && "$same" != false ]]; then
    provision::error "Failed to update routes in pomerium-config - Pomerium not reloaded"
    return 1
  fi
  if [[ "$same" == true ]]; then
    provision::info "Pomerium already has the routes of $label - not reloaded"
    return 0
  fi

  # The manifest is one JSON document, so a cut-off one is refused, not applied.
  if ! ( set +e; set -o pipefail
      jq -c --arg ns "$namespace_sso" --arg a "$PROVISION_POMERIUM_PENDING" '{apiVersion: "v1", kind: "Secret", type: "Opaque",
          metadata: {name: "pomerium-config", namespace: $ns, annotations: {($a): "true"}},
          data: {"config.yaml": (.config | @base64)}}' <&9 2>/dev/null |
        kubectl -n "$namespace_sso" apply -f - >/dev/null 2>&1 ); then
    provision::error "Failed to update pomerium-config secret"
    return 1
  fi

  provision::_pomerium_restart_found "$namespace_sso" "pomerium-config updated" || return 1

  provision::info "Reloaded Pomerium routes from $label"
  return 0
}

# Restart whichever Pomerium Deployment there is, so that it reads pomerium-config. WHY starts the
# messages. --ignore-not-found tells absence (exit 0, no output) from a failed lookup (Forbidden,
# unreachable API: non-zero), which is an error: the restart stays owed, and a caller keeps its
# routes file as it was, so the next run restarts.
# Usage: provision::_pomerium_restart_found NAMESPACE_SSO WHY
provision::_pomerium_restart_found() {
  local ns="$1" why="$2" deploy="" name found rc=0
  for name in pomerium-proxy pomerium; do
    if ! found=$(kubectl -n "$ns" get deploy "$name" --ignore-not-found -o name 2>/dev/null); then
      provision::error "${why}, but looking up deployment/${name} in ${ns} failed - not restarted"
      return 1
    fi
    if [[ -n "$found" ]]; then
      deploy="$name"
      break
    fi
  done
  if [[ -z "$deploy" ]]; then
    provision::warn "No pomerium-proxy or pomerium deployment in ${ns}: ${why}, nothing restarted"
    provision::pomerium_restart_done "$ns"
    return 0
  fi
  provision::pomerium_restart "$ns" "$deploy" || rc=$?
  case "$rc" in
    0) ;;
    1) provision::error "${why}, but restarting deployment/${deploy} failed; the next run restarts it"; return 1 ;;
    *) provision::error "${why} and deployment/${deploy} told to restart, but the rollout is not known to have finished (60 s ran out, or its status could not be read); the next run restarts it again. See: kubectl -n ${ns} rollout status deployment/${deploy}"; return 1 ;;
  esac
}

# Restart Pomerium when an earlier run left that undone: one read, of that annotation alone.
# A failed read is a warning: the caller has nothing to change, most callers only warn about a
# failure here, and the others would stop a run that has nothing to do with it.
# Usage: provision::_pomerium_restart_if_owed NAMESPACE_SSO   -> 1: it is owed and failed
provision::_pomerium_restart_if_owed() {
  local owed
  if ! owed=$(kubectl -n "$1" get secret pomerium-config --ignore-not-found \
       -o "jsonpath={.metadata.annotations.${PROVISION_POMERIUM_PENDING}}" 2>/dev/null); then
    provision::warn "Cannot read ${1}/pomerium-config: not known whether an earlier run still owes Pomerium a restart. If one failed, run tools/k3s/apply-pomerium-routes.sh"
    return 0
  fi
  [[ -n "$owed" ]] || return 0
  provision::_pomerium_restart_found "$1" "A restart of Pomerium is owed from an earlier run" || return 1
  provision::info "Restarted Pomerium, as an earlier run still owed"
}

# Add or update the catch-all route of FROM_URL in the environment's pomerium-routes.yaml.
# Usage: provision::pomerium_routes_add FROM_URL TO_URL [NAMESPACE_SSO] [PRESERVE_HOST=true] [PASS_ID=true] [ALLOW_ANY=true] [EXTRA_JSON={}]
#   ALLOW_ANY is the access of a new route only: a route of FROM_URL that is already in the file
#   keeps its access fields (policy, allowed_*, allow_any_authenticated_user, ...); ALLOW_ANY is
#   written only when it has none (provision::_pomerium_route_merge).
#   EXTRA_JSON: a JSON object of further route options merged over the route, e.g.
#   '{"set_response_headers": {"Content-Security-Policy": "frame-ancestors '\''self'\''"}}'.
#   Objects merge key by key and a null value removes that key from the route, so
#   '{"set_response_headers": {"Content-Security-Policy": null}}' takes back only that header.
#   The default {} leaves the route exactly as without it.
provision::pomerium_routes_add() { provision::without_xtrace provision::_guarded provision::_pomerium_routes_add "$@"; }
provision::_pomerium_routes_add() {
  local from_url="$1" to_url="$2" namespace_sso="${3:-sso}"
  local preserve_host="${4:-true}" pass_identity_headers="${5:-true}" allow_any="${6:-true}"
  local extra="${7:-}"
  [[ -n "$extra" ]] || extra='{}'

  if [[ -z "$from_url" || -z "$to_url" ]]; then
    provision::error "pomerium_routes_add: FROM_URL and TO_URL are required"
    return 1
  fi
  if ! printf '%s' "$extra" | jq -e 'type == "object"' >/dev/null 2>&1; then
    provision::error "pomerium_routes_add: EXTRA_JSON must be a JSON object"
    return 1
  fi
  local route
  # EXTRA_JSON can hold header values: on stdin, not on the command line.
  route=$(printf '%s' "$extra" | jq -c --arg f "$from_url" --arg t "$to_url" --argjson ph "$preserve_host" \
    --argjson pi "$pass_identity_headers" --argjson any "$allow_any" \
    '{from: $f, to: $t, preserve_host_header: $ph, pass_identity_headers: $pi, allow_any_authenticated_user: $any} + .' 2>/dev/null) || {
    provision::error "pomerium_routes_add: PRESERVE_HOST, PASS_ID and ALLOW_ANY must be true or false"
    return 1
  }
  provision::_pomerium_routes_upsert "$from_url" "$route" "$namespace_sso" default
}

# Add or update a route that only members of the given groups may use (Pomerium policy on the
# groups claim, which Dex fills with "<github-org>:<team>"). The groups are the route's access:
# they replace the access fields of a route of FROM_URL already in the file.
# Usage: provision::pomerium_routes_add_for_groups FROM_URL TO_URL GROUPS [NAMESPACE_SSO] [PRESERVE_HOST=true] [PASS_ID=true] [EXTRA_JSON={}]
#   GROUPS: comma-separated, e.g. "my-org:admins" or "my-org:admins,my-org:dba"
#   EXTRA_JSON: as for provision::pomerium_routes_add (its access fields are ignored)
provision::pomerium_routes_add_for_groups() { provision::without_xtrace provision::_guarded provision::_pomerium_routes_add_for_groups "$@"; }
provision::_pomerium_routes_add_for_groups() {
  local from_url="$1" to_url="$2" groups="$3" namespace_sso="${4:-sso}"
  local preserve_host="${5:-true}" pass_identity_headers="${6:-true}"
  local extra="${7:-}"
  [[ -n "$extra" ]] || extra='{}'

  if [[ -z "$from_url" || -z "$to_url" || -z "$groups" ]]; then
    provision::error "pomerium_routes_add_for_groups: FROM_URL, TO_URL and GROUPS are required"
    return 1
  fi
  if ! printf '%s' "$extra" | jq -e 'type == "object"' >/dev/null 2>&1; then
    provision::error "pomerium_routes_add_for_groups: EXTRA_JSON must be a JSON object"
    return 1
  fi
  local route
  route=$(printf '%s' "$extra" | jq -c --arg f "$from_url" --arg t "$to_url" --arg g "$groups" --argjson ph "$preserve_host" \
    --argjson pi "$pass_identity_headers" --argjson acc "$PROVISION_POMERIUM_ACCESS_KEYS" \
    '. as $extra | {from: $f, to: $t, preserve_host_header: $ph, pass_identity_headers: $pi}
     + ($extra | with_entries(select(.key | IN($acc[]) | not)))
     + {policy: [{allow: {or: [($g | '"$PROVISION_POMERIUM_GROUPS_JQ"')[] | {"claim/groups": .}]}}]}' 2>/dev/null) || {
    provision::error "pomerium_routes_add_for_groups: PRESERVE_HOST and PASS_ID must be true or false"
    return 1
  }
  provision::_pomerium_routes_upsert "$from_url" "$route" "$namespace_sso" explicit
}

# The entries of a GROUPS list (comma-separated "<github-org>:<team>") as the route renders them: a
# jq filter from the string to an array. provision::pomerium_groups_valid checks the same entries.
PROVISION_POMERIUM_GROUPS_JQ='[split(",")[] | gsub("^\\s+|\\s+$"; "") | select(length > 0)]'

# The keys of a Pomerium route that decide who may use it.
PROVISION_POMERIUM_ACCESS_KEYS='["policy","allow_any_authenticated_user","allow_public_unauthenticated_access","allowed_users","allowed_domains","allowed_groups","allowed_idp_claims"]'

# The route an upsert of ROUTE_JSON makes of EXISTING_JSON (a route object, or null for none). Both
# come on stdin, in that order: a route can hold a literal header secret, which an argument shows.
# Usage: provision::_pomerium_route_merge ACCESS <<both   -> echoes the route
#   No existing route: ROUTE_JSON, its null values left out.
#   Existing route: ROUTE_JSON is merged into it (objects key by key, a null value removes the
#   key; keys ROUTE_JSON does not name stay as they are). Access fields
#   (PROVISION_POMERIUM_ACCESS_KEYS):
#     ACCESS=default   the existing route's access fields stay, ROUTE_JSON's are dropped; only a
#                      route without any access field takes ROUTE_JSON's (the old behaviour)
#     ACCESS=explicit  ROUTE_JSON's access fields replace all of the existing route's
provision::_pomerium_route_merge() {
  jq -cn --arg mode "${1:-default}" --argjson acc "$PROVISION_POMERIUM_ACCESS_KEYS" '
    def merge($b):
      reduce ($b | keys_unsorted[]) as $k (.;
        if $b[$k] == null then del(.[$k])
        elif ($b[$k] | type) == "object" then
          .[$k] = ((if (.[$k] | type) == "object" then .[$k] else {} end) | merge($b[$k]))
          | if .[$k] == {} and ($b[$k] | length) > 0 then del(.[$k]) else . end
        else .[$k] = $b[$k] end);
    input as $e | input as $r
    | ($r | with_entries(select(.key | IN($acc[])))) as $racc
    | ($r | with_entries(select(.key | IN($acc[]) | not))) as $rrest
    | if $e == null then {} | merge($r)
      else
        ($e | merge($rrest))
        | if $mode == "explicit" or ([$e | keys[] | IN($acc[])] | any | not) then
            reduce $acc[] as $a (.; if $racc | has($a) then . else del(.[$a]) end) | merge($racc)
          else . end
      end' 2>/dev/null || {
    provision::error "The route could not be merged with the one in the routes file"
    return 1
  }
}

# Upsert the host's catch-all route (same .from, no prefix/path/regex) with ROUTE_JSON and reload
# Pomerium. The route keeps its place in the file and is changed path by path (setpath/delpaths of
# the keys that differ, down into objects), so comments, the keys around a changed one and the
# routes around it stay; a new route goes last. Routes on the same host that match only a path
# (e.g. Grafana's /mcp route) are not touched; further catch-all duplicates are removed.
# The update is staged in a temp copy and committed by provision::_pomerium_routes_commit: no
# change, no reload; a failed reload leaves the routes file as it was and returns 1 (a rerun
# retries).
# The file may still hold literal header secrets next to references, so all of this runs with xtrace
# off (the public functions see to it), routes go to jq and yq on stdin, and the staged copy is
# removed on a signal too. They also guard the whole run: a signal at any step ends the shell.
# Usage: provision::_pomerium_routes_upsert FROM_URL ROUTE_JSON [NAMESPACE_SSO] [ACCESS=default|explicit]
#   ACCESS: see provision::_pomerium_route_merge
provision::_pomerium_routes_upsert() {
  local routes_file
  if ! routes_file=$(provision::pomerium_routes_file); then
    return 1
  fi
  provision::_with_staged_routes provision::_pomerium_routes_upsert_staged \
    "$routes_file" "$@"
}

# Run COMMAND with a new temp file as its first argument; the file is removed afterwards, and when
# the shell is ended meanwhile.
# Usage: provision::_with_staged_routes COMMAND [args...]
provision::_with_staged_routes() {
  local _cmd="$1" _staged _rc=0
  shift
  _staged=$(mktemp "${TMPDIR:-/tmp}/pomerium-routes.XXXXXX") || return 1
  provision::_guard_add "$_staged"
  "$_cmd" "$_staged" "$@" || _rc=$?
  provision::_guard_drop "$_staged"
  return "$_rc"
}

# Usage: provision::_pomerium_routes_upsert_staged TMP_OUT ROUTES_FILE FROM_URL ROUTE_JSON [NAMESPACE_SSO] [ACCESS]
provision::_pomerium_routes_upsert_staged() {
  local tmp_out="$1" routes_file="$2" from_url="$3" route="$4" namespace_sso="${5:-sso}" access="${6:-default}"

  # The staged copy; a missing file starts from the initial structure.
  if [[ -f "$routes_file" ]]; then
    if ! cp "$routes_file" "$tmp_out"; then
      provision::error "Failed to read $routes_file"
      return 1
    fi
  else
    provision::info "Creating new pomerium-routes.yaml at: $routes_file"
    printf 'config:\n  routes: []\n' > "$tmp_out"
  fi

  # Every step is checked on its own: callers run this inside `if` / `||`, where errexit is off.
  # A pipe whose first command failed gives jq nothing to read, hence the checks for no output.
  local matches idx dups
  if ! matches=$(yq -o=json -I=0 '.config.routes // []' "$tmp_out" 2>/dev/null | jq -c --arg f "$from_url" \
       '[to_entries[] | select(.value.from == $f and (.value | has("prefix") or has("path") or has("regex") | not)) | .key]' 2>/dev/null) ||
     [[ -z "$matches" ]] ||
     ! idx=$(jq -r '.[0] // empty' <<<"$matches" 2>/dev/null) ||
     ! dups=$(jq -r '.[1:] | reverse[]' <<<"$matches" 2>/dev/null); then
    provision::error "Failed to read the routes of $routes_file"
    return 1
  fi
  if [[ -z "$idx" ]]; then
    local merged
    merged=$(printf 'null\n%s\n' "$route" | provision::_pomerium_route_merge "$access") || return 1
    if ! printf '%s\n' "$merged" |
        yq eval -i '.config.routes += [load("/dev/stdin") | ... style=""]' "$tmp_out" 2>/dev/null; then
      provision::error "Failed to add the route for ${from_url} to $routes_file using yq"
      return 1
    fi
  else
    local existing merged ops op kind path
    if ! existing=$(yq -o=json -I=0 ".config.routes[${idx}]" "$tmp_out" 2>/dev/null) || [[ -z "$existing" ]]; then
      provision::error "Failed to read the route for ${from_url} in $routes_file"
      return 1
    fi
    merged=$(printf '%s\n' "$existing" "$route" | provision::_pomerium_route_merge "$access") || return 1
    # Path by path: an object present on both sides is descended into, so a changed header
    # leaves its sibling headers' nodes (and their comments) alone; anything else that differs
    # is set whole, and keys that went are deleted.
    if ! ops=$(printf '%s\n' "$existing" "$merged" | jq -cn '
        def ops($a; $b; $p):
          if ($a | type) == "object" and ($b | type) == "object" then
            (($b | keys_unsorted[]) as $k
              | if $a | has($k) then ops($a[$k]; $b[$k]; $p + [$k]) else {set: ($p + [$k]), value: $b[$k]} end),
            (($a | keys_unsorted[]) as $k | select($b | has($k) | not) | {del: ($p + [$k])})
          elif $a == $b then empty
          else {set: $p, value: $b} end;
        input as $e | input as $m | ops($e; $m; [])' 2>/dev/null); then
      provision::error "Failed to compare the route for ${from_url} with its update"
      return 1
    fi
    while IFS= read -r op; do
      [[ -n "$op" ]] || continue
      # A failed read here must not fall through to a delete.
      if ! kind=$(printf '%s' "$op" | jq -r 'if has("set") then "set" elif has("del") then "del" else error("bad op") end' 2>/dev/null) ||
         ! path=$(printf '%s' "$op" | jq -c '.set // .del' 2>/dev/null); then
        provision::error "Failed to read an update of the route for ${from_url}"
        return 1
      fi
      if [[ "$kind" == set ]]; then
        printf '%s' "$op" | jq -c '.value' | P="$path" yq eval -i \
          ".config.routes[${idx}] |= setpath(env(P); load(\"/dev/stdin\") | ... style=\"\")" "$tmp_out" 2>/dev/null
      else
        P="$path" yq eval -i ".config.routes[${idx}] |= delpaths([env(P)])" "$tmp_out" 2>/dev/null
      fi || {
        provision::error "Failed to update ${path} of the route for ${from_url} using yq"
        return 1
      }
    done < <(printf '%s\n' "$ops")
    # The route in the file must now be the merged one; anything else is not written.
    if ! { yq -o=json -I=0 ".config.routes[${idx}]" "$tmp_out" 2>/dev/null; printf '%s\n' "$merged"; } |
        jq -se 'length == 2 and .[0] == .[1]' >/dev/null 2>&1; then
      provision::error "The route for ${from_url} did not come out as intended; $routes_file left unchanged"
      return 1
    fi
    # Further catch-all routes of the same host never match (Pomerium takes the first): drop them,
    # last first so the indexes stay valid.
    local dup
    for dup in $dups; do
      if ! yq eval -i "del(.config.routes[${dup}])" "$tmp_out" 2>/dev/null; then
        provision::error "Failed to remove a duplicate route for ${from_url} from $routes_file using yq"
        return 1
      fi
    done
  fi

  provision::_pomerium_routes_commit "$routes_file" "$tmp_out" "$namespace_sso" \
    "${from_url} -> $(printf '%s' "$route" | jq -r .to 2>/dev/null)"
}

# Put the staged routes STAGED_FILE in place of ROUTES_FILE.
#   * Byte for byte the same and without secret references: nothing is compared or written. Only a
#     restart that an earlier run still owes is done (_pomerium_restart_if_owed).
#   * With references the same text can stand for a new value (a rotated secret), and another text
#     for the same one, so the resolved routes are compared with the live ones: see
#     provision::pomerium_reload_routes, which reloads only on a difference or an owed restart.
#   * ROUTES_FILE is replaced (provision::_replace_file_atomic) when its text differs, and only after
#     that step worked. A failure leaves ROUTES_FILE as it was, so the next run sees the same
#     difference and retries; a failed write after a good reload is reported too (the next run
#     writes it).
# Usage: provision::_pomerium_routes_commit ROUTES_FILE STAGED_FILE NAMESPACE_SSO WHAT
provision::_pomerium_routes_commit() {
  local routes_file="$1" staged="$2" namespace_sso="$3" what="$4" unchanged=0 refs=0
  if [[ -f "$routes_file" ]] && cmp -s "$staged" "$routes_file"; then
    unchanged=1
    provision::pomerium_routes_has_refs "$staged" || refs=$?
    if (( refs == 2 )); then
      provision::error "$routes_file could not be checked for secret references - Pomerium not reloaded"
      return 1
    elif (( refs == 1 )); then
      provision::info "Route in $routes_file unchanged: ${what} - routes not reloaded"
      provision::_pomerium_restart_if_owed "$namespace_sso"
      return
    fi
  fi
  # Where the write will land (the referent when the routes file is a symlink), checked before
  # the reload so that a path we cannot write never gets a reload ahead of it.
  local real
  if ! real=$(provision::_resolve_symlinks "$routes_file") || [[ ! -d "$(dirname "$real")" ]]; then
    provision::error "Cannot resolve where $routes_file points (a symlink loop, or its directory is missing) - Pomerium not reloaded"
    return 1
  fi
  if ! provision::pomerium_reload_routes "$namespace_sso" "$staged" "$routes_file (staged)"; then
    provision::error "The reload of Pomerium failed or is not confirmed (see above); $routes_file left as it was, a rerun retries: ${what}"
    return 1
  fi
  if (( unchanged )); then
    provision::info "Route in $routes_file unchanged: ${what}"
    return 0
  fi
  if ! provision::_replace_file_atomic "$routes_file" "$staged"; then
    provision::error "Pomerium has the new routes, but $routes_file was not written; a rerun writes it: ${what}"
    return 1
  fi
  if [[ "$real" != "$routes_file" ]]; then
    provision::info "Updated route in $routes_file (symlink kept, wrote $real): ${what}"
  else
    provision::info "Updated route in $routes_file: ${what}"
  fi
  return 0
}

# The file PATH finally names, following symlinks (relative ones against the link's directory),
# with plain readlink, which macOS and GNU both have (no readlink -f / realpath). A path that is
# not a symlink comes back as it is. Returns 1 after 40 hops (a loop) or a failed readlink.
# Usage: provision::_resolve_symlinks PATH   -> echoes the path
provision::_resolve_symlinks() {
  local path="$1" link hops=0
  while [[ -L "$path" ]]; do
    hops=$((hops + 1))
    (( hops <= 40 )) || return 1
    link=$(readlink "$path") || return 1
    case "$link" in
      /*) path="$link" ;;
      *) path="$(dirname "$path")/${link}" ;;
    esac
  done
  printf '%s\n' "$path"
}

# Replace TARGET with the content of SOURCE atomically. A symlink TARGET stays a symlink: its
# referent (provision::_resolve_symlinks) is what gets replaced. A temp file next to that file gets
# its mode (cp -p; a new file gets 0666 minus the umask), the content, a byte-for-byte check
# against SOURCE, then mv over it. A failed or short write leaves it untouched and returns 1.
# Usage: provision::_replace_file_atomic TARGET SOURCE
provision::_replace_file_atomic() {
  local target="$1" source="$2" dir base stage
  if ! target=$(provision::_resolve_symlinks "$1"); then
    provision::error "Cannot resolve where $1 points (symlink loop?); left as it was"
    return 1
  fi
  dir=$(dirname "$target") base=$(basename "$target")
  stage=$(mktemp "${dir}/.${base}.XXXXXX") || { provision::error "Cannot create a temp file in ${dir}"; return 1; }
  provision::_guard_add "$stage"   # it holds what the routes file holds, next to it
  if [[ -e "$target" ]]; then
    cp -p "$target" "$stage" || { provision::error "Cannot copy the mode of ${target}"; provision::_guard_drop "$stage"; return 1; }
  else
    chmod "$(printf '%o' $(( 0666 & ~8#$(umask) )))" "$stage" || { provision::error "Cannot set the mode of ${stage}"; provision::_guard_drop "$stage"; return 1; }
  fi
  if ! cat "$source" > "$stage" || ! cmp -s "$source" "$stage"; then
    provision::error "Writing ${stage} failed or came out short; ${target} left as it was"
    provision::_guard_drop "$stage"
    return 1
  fi
  if ! mv -f "$stage" "$target"; then
    provision::error "Cannot move ${stage} over ${target}; ${target} left as it was"
    provision::_guard_drop "$stage"
    return 1
  fi
  provision::_guard_drop "$stage"
}

# Comma-separated "<github-org>:<team>" list, as GRAFANA_ALLOWED_GROUPS takes it. The entries are
# exactly the ones provision::pomerium_routes_add_for_groups renders (PROVISION_POMERIUM_GROUPS_JQ:
# split on commas, blanks trimmed, empty entries dropped; no pathname expansion): at least one,
# and each of that form (so no "*", no blanks inside).
# Usage: provision::pomerium_groups_valid GROUPS   -> returns 0 or 1
provision::pomerium_groups_valid() {
  jq -en --arg g "$1" '($g | '"$PROVISION_POMERIUM_GROUPS_JQ"') as $e
    | ($e | length > 0)
      and ($e | all(test("\\A[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?:[A-Za-z0-9._-]+\\z")))' >/dev/null 2>&1
}

# Remove a route by its FROM_URL from the environment's pomerium-routes.yaml (committed like an
# upsert: no change, no reload; a failed reload leaves the file as it was and returns 1)
provision::pomerium_routes_remove() { provision::without_xtrace provision::_guarded provision::_pomerium_routes_remove "$@"; }
provision::_pomerium_routes_remove() {
  local from_url="$1" namespace_sso="${2:-sso}"
  if [[ -z "$from_url" ]]; then
    provision::error "pomerium_routes_remove: FROM_URL is required"
    return 1
  fi

  local routes_file
  if ! routes_file=$(provision::pomerium_routes_file); then
    return 1
  fi

  if [[ ! -f "$routes_file" ]]; then
    provision::warn "Routes file does not exist: $routes_file"
    return 0
  fi

  provision::_with_staged_routes provision::_pomerium_routes_remove_staged \
    "$routes_file" "$from_url" "$namespace_sso"
}
provision::_pomerium_routes_remove_staged() {
  local tmp_out="$1" routes_file="$2" from_url="$3" namespace_sso="$4"
  if ! FROM="$from_url" yq eval '.config.routes |= map(select(.from != strenv(FROM)))' \
    "$routes_file" > "$tmp_out" 2>/dev/null; then
    provision::error "Failed to remove route from $routes_file using yq"
    return 1
  fi

  provision::_pomerium_routes_commit "$routes_file" "$tmp_out" "$namespace_sso" "removed ${from_url}"
}

# --- Grafana API (from inside the grafana pod) -----------------------------------
# The running Grafana pod of NAMESPACE (not one being terminated by a rollout).
# Usage: provision::grafana_pod NAMESPACE  -> echoes the pod name, or returns 1
provision::grafana_pod() {
  local ns="$1" pod
  pod=$(kubectl -n "$ns" get pods -l app.kubernetes.io/name=grafana -o json 2>/dev/null | \
    jq -r '[.items[] | select(.metadata.deletionTimestamp == null and .status.phase == "Running")][0].metadata.name // empty')
  [[ -n "$pod" ]] || return 1
  echo "$pod"
}

# Call Grafana's HTTP API inside the grafana pod, as the admin the pod is configured
# with (GF_SECURITY_ADMIN_USER/PASSWORD, from secret/grafana). The credentials are
# expanded inside the pod and never reach this machine; only the response body comes
# back. The image's busybox wget speaks GET and POST only, and exits non-zero on any
# HTTP error status (a 401 included), which is what callers test.
# Usage: provision::grafana_api NAMESPACE GET|POST PATH [JSON_BODY]
provision::grafana_api() {
  local ns="$1" pod
  shift
  pod=$(provision::grafana_pod "$ns") || { provision::error "No running Grafana pod in namespace ${ns}"; return 1; }
  # shellcheck disable=SC2016  # expanded by the pod's shell, not this one
  kubectl -n "$ns" exec "$pod" -c grafana -- sh -c '
    auth="Authorization: Basic $(printf "%s:%s" "$GF_SECURITY_ADMIN_USER" "$GF_SECURITY_ADMIN_PASSWORD" | base64 | tr -d "\n")"
    if [ "$1" = POST ]; then
      wget -q -O- --header "$auth" --header "Content-Type: application/json" --post-data "$3" "http://localhost:3000$2"
    else
      wget -q -O- --header "$auth" "http://localhost:3000$2"
    fi' sh "$@"
}

# --- k3s-bundled Traefik: HTTP->HTTPS redirect, HSTS, client IPs ---------------------
# Prints the HelmChartConfig the server provisioners drop into
# /var/lib/rancher/k3s/server/manifests/traefik-config.yaml before k3s first starts. k3s's
# helm-controller merges it over the bundled Traefik chart's values:
#   * the `web` entrypoint answers every request with a 301 to https://<same host><same path>;
#   * every router on `websecure` gets the Middleware kube-system/hsts
#     (Strict-Transport-Security max-age=TRAEFIK_HSTS_MAX_AGE, no includeSubDomains, no preload);
#   * the Service keeps externalTrafficPolicy: Local (real client IPs; the provisioners' step 14b
#     also patches it, that patch is now a no-op).
# Version-independent on purpose: the chart moved the redirect keys between majors
# (<= 38: ports.web.redirections, >= 39: ports.web.http.redirections; a wrong key fails the
# chart schema), and the provisioners install whatever k3s the stable channel ships. The
# static Traefik flags (additionalArguments) and extraObjects mean the same on 38 and 40;
# `to=:443` is what the chart itself renders (the exposed port, not the pod's 8443).
# The redirect is safe for certificates only while every ClusterIssuer solves DNS-01
# (identity.sh's do): an entrypoint redirect also catches /.well-known/acme-challenge/.
# Knobs (env.properties): TRAEFIK_HTTPS_REDIRECT (default true), TRAEFIK_HSTS_MAX_AGE (seconds,
# default 300; 0 = no HSTS). Start at 300 and raise in steps (86400, then 31536000) once every
# host is known to serve HTTPS; see the provision skill, "Traefik edge".
# TRAEFIK_IMAGE_TAG (default empty = the Traefik k3s bundles): an upstream docker.io/traefik
# tag, e.g. v3.7.22@sha256:<index digest>, for when Traefik ships a security fix before k3s
# bundles it (k3s v1.36.7 still ships 3.7.19, while 3.7.20-3.7.22 fix high advisories). Only a
# patch release of the bundled minor belongs here: the bundled chart's CRDs and templates are
# made for that minor. Drop the knob once k3s bundles the same version or newer, or it holds
# Traefik back.
# Usage: provision::k3s_traefik_config [MAX_AGE] [REDIRECT]
provision::k3s_traefik_config() {
  local max_age="${1:-${TRAEFIK_HSTS_MAX_AGE:-300}}" redirect="${2:-${TRAEFIK_HTTPS_REDIRECT:-true}}"
  local image_tag="${TRAEFIK_IMAGE_TAG:-}"
  if ! [[ "$max_age" =~ ^[0-9]+$ ]]; then
    provision::error "TRAEFIK_HSTS_MAX_AGE must be a whole number of seconds (got '${max_age}')"
    return 1
  fi
  if [[ -n "$image_tag" && ! "$image_tag" =~ ^v[0-9]+\.[0-9]+\.[0-9]+(@sha256:[a-f0-9]{64})?$ ]]; then
    provision::error "TRAEFIK_IMAGE_TAG must be an upstream tag such as v3.7.22, optionally @sha256:<digest> (got '${image_tag}')"
    return 1
  fi
  cat <<YAML
# Written by infra-skills (provision::k3s_traefik_config). k3s applies this file on every
# start and whenever the file changes, so edit this file, not the live object (a kubectl
# edit lasts only until the next k3s restart).
apiVersion: helm.cattle.io/v1
kind: HelmChartConfig
metadata:
  name: traefik
  namespace: kube-system
spec:
  valuesContent: |-
    service:
      spec:
        externalTrafficPolicy: Local
YAML
  if [[ -n "$image_tag" ]]; then
    # k3s renders image.repository rancher/mirrored-library-traefik, which lags upstream
    # patch releases; registry stays the chart's docker.io.
    cat <<YAML
    image:
      repository: traefik
      tag: "${image_tag}"
YAML
  fi
  if [[ "$redirect" == "true" || "$max_age" -gt 0 ]]; then
    echo "    additionalArguments:"
  fi
  if [[ "$redirect" == "true" ]]; then
    cat <<'YAML'
      - "--entryPoints.web.http.redirections.entryPoint.to=:443"
      - "--entryPoints.web.http.redirections.entryPoint.scheme=https"
      - "--entryPoints.web.http.redirections.entryPoint.permanent=true"
YAML
  fi
  if [[ "$max_age" -gt 0 ]]; then
    cat <<YAML
      - "--entryPoints.websecure.http.middlewares=kube-system-hsts@kubernetescrd"
    extraObjects:
      - apiVersion: traefik.io/v1alpha1
        kind: Middleware
        metadata:
          name: hsts
          namespace: kube-system
        spec:
          headers:
            stsSeconds: ${max_age}
            stsIncludeSubdomains: false
            stsPreload: false
            forceSTSHeader: true
YAML
  fi
}

# --- Tailscale tags ----------------------------------------------------------------------------
# The tailnet is segmented by tags: each environment's servers carry one tag (e.g. tag:env-prod),
# special workers their own (e.g. tag:gpu-worker), tenant workers tag:tenant-<tenant>. A tagged
# device is owned by the tag, not by a user: it reaches only what the policy grants that tag, and
# its node key does not expire. A device that joins with a user's auth key, or with no tag, is
# user-owned instead: autogroup:member, which usually reaches everything, and key expiry is on.
#
# env.properties key TAILSCALE_TAG (one tag, e.g. TAILSCALE_TAG=tag:env-prod). Every provisioner
# that runs `tailscale up` mints the auth key with this tag and passes --advertise-tags with it,
# so a re-provision keeps the device's tag. The tag must be in tagOwners of the tailnet policy,
# owned by the Tailscale API key's user (or that user must be an admin), or the key is refused.

# Validates TAILSCALE_TAG, as read from the node's own env.properties, and prints it. The caller
# must unset TAILSCALE_TAG before it sources that file, so a value exported in the operator's shell
# never becomes a node's identity.
#   Server or worker (no TENANT argument): unset prints nothing and warns that the device joins
#   untagged (the old behaviour); a tenant tag (tag:tenant-*) is refused, since a server or a
#   private worker must never take a tenant's identity.
#   Tenant worker (TENANT argument): the only tag allowed is tag:tenant-<TENANT>, also the default.
# Malformed or refused: error, returns 1, before any API call.
# Usage: tag=$(provision::tailscale_tag <what, for messages, e.g. the env file> [TENANT]) || exit 1
provision::tailscale_tag() {
  local what="${1:-env.properties}" tenant="${2:-}" tag="${TAILSCALE_TAG:-}"
  if [[ -n "$tenant" ]]; then
    if [[ -n "$tag" && "$tag" != "tag:tenant-${tenant}" ]]; then
      provision::error "A worker of tenant ${tenant} must carry tag:tenant-${tenant}; TAILSCALE_TAG is '${tag}' (${what}). Remove it or set it to tag:tenant-${tenant}."
      return 1
    fi
    printf 'tag:tenant-%s\n' "$tenant"
    return 0
  fi
  if [[ -z "$tag" ]]; then
    provision::warn "TAILSCALE_TAG is not set (${what}): the device joins the tailnet untagged, user-owned" \
      "(autogroup:member reach, key expiry on). Set TAILSCALE_TAG=tag:<name> (e.g. tag:env-<env>) in env.properties."
    return 0
  fi
  if [[ ! "$tag" =~ ^tag:[A-Za-z0-9-]+$ ]]; then
    provision::error "TAILSCALE_TAG must be one tag of the form tag:<name> (letters, digits, dashes); got '${tag}' (${what})"
    return 1
  fi
  if [[ "$tag" == tag:tenant-* ]]; then
    provision::error "TAILSCALE_TAG '${tag}' is a tenant tag; a server or a cluster worker must not carry one (${what}). Tenant workers: provision-hetzner-cloud.sh --worker."
    return 1
  fi
  printf '%s\n' "$tag"
}

# Secrets and xtrace. `bash -x` prints every assignment and every command with its arguments, so a
# key read into a variable, passed on a command line or returned by $(...) ends up in the trace.
# Run the code that holds a Tailscale API key or auth key with xtrace off:
#   provision::without_xtrace <command> [args...]   a function call; the arguments must not be secrets
#   provision::xtrace_off ... provision::xtrace_restore   around a stretch of top-level code (not nested)
provision::without_xtrace() {
  local _xt=0
  case $- in *x*) _xt=1 ;; esac
  { set +x; } 2>/dev/null
  "$@"
  local _rc=$?
  if [[ $_xt == 1 ]]; then set -x; fi
  return $_rc
}
provision::xtrace_off() {
  PROVISION_XTRACE_WAS=0
  case $- in *x*) PROVISION_XTRACE_WAS=1 ;; esac
  { set +x; } 2>/dev/null
}
provision::xtrace_restore() {
  if [[ "${PROVISION_XTRACE_WAS:-0}" == 1 ]]; then PROVISION_XTRACE_WAS=0; set -x; fi
  return 0
}
# Create or update an Opaque Secret whose value for KEY is in the variable VAR. The value goes to
# kubectl on stdin, so it is in no argument and, with xtrace off, in no trace. The kubectl arguments
# (other keys with --from-literal) must not be secrets. Prints what kubectl apply prints.
# Usage: provision::apply_secret_value NAMESPACE NAME KEY VAR [kubectl create secret generic args...]
# Returns 1 after an error for an empty value or a failed write.
provision::apply_secret_value() { provision::without_xtrace provision::_apply_secret_value "$@"; }
provision::_apply_secret_value() {
  local _ns="$1" _name="$2" _key="$3" _var="$4" _doc
  shift 4
  [[ -n "${!_var:-}" ]] || { provision::error "Secret ${_ns}/${_name}: no value for ${_key}; not written"; return 1; }
  _doc=$(printf '%s' "${!_var}" | kubectl -n "$_ns" create secret generic "$_name" "$@" \
    --from-file="${_key}=/dev/stdin" --dry-run=client -o yaml) || {
    provision::error "Could not prepare Secret ${_ns}/${_name}"
    return 1
  }
  printf '%s\n' "$_doc" | kubectl apply -f - 2>/dev/null || {
    provision::error "Could not write Secret ${_ns}/${_name} (kubectl's error is not shown, it can hold the values)"
    return 1
  }
}

# Applies an encrypted manifest of Secrets. sops's own error is shown; kubectl's is not, because a refused
# update prints the Secret's patch. Prints what kubectl apply prints.
# Usage: provision::apply_sops_secrets FILE "Secrets awg-server and awg-nexus-reader"
provision::apply_sops_secrets() {
  local _st
  sops -d "$1" | kubectl apply -f - 2>/dev/null || {
    _st=("${PIPESTATUS[@]}")
    if [[ ${_st[0]} != 0 ]]; then
      provision::error "Could not decrypt $1 (sops's error is above); $2 not applied"
    else
      provision::error "Could not apply $2 from $1 (kubectl's error is not shown, it can hold the values)"
    fi
    return 1
  }
}

# Sets a GitHub secret to the value of a variable. The value goes to gh on stdin, not as --body, which
# every user of this machine could read in the process list. Arguments after the variable go to gh.
# Usage: provision::gh_secret_set NEXUS_PASSWORD NEXUS_PASSWORD --repo org/app --env prod
provision::gh_secret_set() { provision::without_xtrace provision::_gh_secret_set "$@"; }
provision::_gh_secret_set() {
  local _name="$1" _var="$2"
  shift 2
  [[ -n "${!_var:-}" ]] || { provision::error "GitHub secret ${_name}: no value; not set"; return 1; }
  case "${!_var}" in
    *$'\n'|*$'\r') provision::warn "GitHub secret ${_name}: the value ends in a line break, which gh takes off: workflows get it without" ;;
  esac
  printf '%s' "${!_var}" | gh secret set "$_name" "$@"
}

# True when the named variable is non-empty, tested with xtrace off: `[[ -n "$TS_API_TOKEN" ]]`
# under bash -x prints the key, inside a condition as anywhere else.
# Usage: if provision::is_set TS_API_TOKEN; then ...
provision::is_set() { provision::without_xtrace provision::_is_set "$1"; }
provision::_is_set() { [[ -n "${!1:-}" ]]; }

# The value of a variable as a double-quoted YAML (and JSON) string, for a credential in a manifest or a
# values file: a blank, #, a quote, a backslash, or a value that looks like a number or true arrives
# unchanged. Call it before the heredoc, where a failure is noticed:
#   pw_yaml=$(provision::yaml_value app_password) || exit 1
provision::yaml_value() { provision::without_xtrace provision::_yaml_value "$1"; }
provision::_yaml_value() { printf '%s' "${!1}" | jq -Rs .; }

# The value of a variable as one single-quoted word for sh, bash and zsh.
provision::sh_value() { provision::without_xtrace provision::_sh_value "$1"; }
provision::_sh_value() {
  local _value="${!1}" _quote="'\\''"
  printf "'%s'\n" "${_value//\'/$_quote}"
}

# Put BYTES random bytes in the variable VAR: random_base64 in base64 on one line, random_hex in hex.
# Returns 1, and leaves VAR alone, when openssl fails or its answer is empty or cut off: call it before
# anything is changed; for a value without some characters, or of a length, there is random_without below.
# On a machine without openssl, random_base64 reads /dev/urandom; random_hex returns 1.
# Usage: provision::random_base64 app_password 24 || exit 1
provision::random_base64() { provision::without_xtrace provision::_random_base64 "$@"; }
provision::_random_base64() {
  local _rand _from="openssl rand" _chars=$(( ($2 * 4 + 2) / 3 )) _pad=""   # a "=" for each byte that the last three lack
  case $(( $2 % 3 )) in 1) _pad="==" ;; 2) _pad="=" ;; esac
  if command -v openssl >/dev/null 2>&1; then
    _rand=$(openssl rand -base64 "$2" 2>/dev/null) || _rand=""
  else
    _from="/dev/urandom (there is no openssl)"
    _rand=$(head -c "$2" /dev/urandom 2>/dev/null | base64) || _rand=""
  fi
  _rand=${_rand//[$'\r\n']/}
  if [[ "${_rand:_chars}" != "$_pad" || ${#_rand} -ne $(( _chars + ${#_pad} )) || "${_rand:0:_chars}" == *[!A-Za-z0-9+/]* ]]; then
    provision::error "${_from} gave no usable random value (empty, cut off or failed)"
    return 1
  fi
  printf -v "$1" '%s' "$_rand"
}
# The same without some characters, cut to LENGTH (`30+`: 30 or more, not cut). How many of them a random value has
# is chance: when too little is left it takes another one, and after five it returns 1 and leaves VAR alone.
# Usage: provision::random_without '+/=' app_password 36 40 || exit 1     (36 bytes, 40 characters)
provision::random_without() { provision::without_xtrace provision::_random_without "$@"; }
provision::_random_without() {
  local _value _try
  for _try in 1 2 3 4 5; do
    provision::_random_base64 _value "$3" || return 1
    _value=${_value//["$1"]/}
    [[ ${#_value} -ge ${4%+} ]] || continue
    [[ $4 == *+ ]] || _value=${_value:0:$4}
    printf -v "$2" '%s' "$_value"
    return 0
  done
  provision::error "no random value of ${4%+} characters after ${_try} tries"
  return 1
}
provision::random_hex() { provision::without_xtrace provision::_random_hex "$@"; }
provision::_random_hex() {
  local _rand
  _rand=$(openssl rand -hex "$2" 2>/dev/null) || _rand=""
  if [[ ${#_rand} -ne $(( $2 * 2 )) || "$_rand" == *[!0-9a-f]* ]]; then
    provision::error "openssl rand gave no usable random value (empty, cut off or failed)"
    return 1
  fi
  printf -v "$1" '%s' "$_rand"
}

# The id of a Tailscale auth or API key (tskey-<kind>-<id>-<secret>), the handle the API takes to
# read or revoke it. Prints nothing and returns 1 for anything else. The id is not a secret.
# Usage: id=$(provision::tailscale_key_id "$key")
provision::tailscale_key_id() {
  local id
  id=$(cut -d- -f3 <<<"${1:-}")
  [[ "${1:-}" == tskey-* && "$id" =~ ^[A-Za-z0-9]+$ ]] || return 1
  printf '%s\n' "$id"
}

# The JSON body of POST /api/v2/tailnet/-/keys: a one-off (single use, one hour) auth key, with
# TAG when given, so the device joins as that tag. The description is capped at 50 characters,
# the API's limit.
# Usage: provision::tailscale_authkey_body <hostname> [ephemeral=false] [preauthorized=true] [tag]
provision::tailscale_authkey_body() {
  local safe_hostname
  safe_hostname=$(printf '%s' "$1" | tr '.' '-' | tr -cd 'A-Za-z0-9-_')
  jq -cn --argjson eph "${2:-false}" --argjson pre "${3:-true}" --arg tag "${4:-}" \
    --arg desc "Provisioning ${safe_hostname}" '{
    capabilities: {devices: {create: {reusable: false, ephemeral: $eph, preauthorized: $pre,
      tags: (if $tag != "" then [$tag] else [] end)}}},
    expirySeconds: 3600,
    description: ($desc | .[0:50])
  }'
}

# Which tag a node's device should carry, read from its env.properties without sourcing it into
# the caller: tag:tenant-<TENANT> for a tenant worker (the only tag provision-hetzner-cloud.sh
# --worker allows), else TAILSCALE_TAG, else nothing.
# Usage: provision::tailscale_expected_tag <env.properties>
provision::tailscale_expected_tag() {
  # shellcheck disable=SC1090
  ( unset TAILSCALE_TAG TENANT; source "$1" >/dev/null 2>&1
    if [[ -n "${TENANT:-}" ]]; then printf 'tag:tenant-%s\n' "$TENANT"
    elif [[ -n "${TAILSCALE_TAG:-}" ]]; then printf '%s\n' "$TAILSCALE_TAG"; fi )
}

# A Tailscale key-API response, safe for a log: the key's id, expiry and tags, or the API's error
# message. Never the key itself (.key holds the secret of a new auth key).
# Usage: dbg "response: $(provision::tailscale_key_response_summary "$body")"
provision::tailscale_key_response_summary() {
  local s
  s=$(jq -c 'if type == "object" then
      {id, expires, tags: .capabilities.devices.create.tags, message} | with_entries(select(.value != null))
    else empty end' <<<"${1:-}" 2>/dev/null) || s=""
  printf '%s\n' "${s:-(no JSON object, ${#1} bytes)}"
}

# An API's answer, read from stdin, without the credentials in it: compact JSON in which the value of every
# password, secret, token, key and user_data field is "(not shown)" (null stays null, and an object keeps its
# fields: Robot has {"key": {"name": ...}}). An answer that is not one JSON object or array (an error page, or one
# that was cut off) cannot be searched for credentials: only its size is printed. An empty answer stays empty.
# Usage: body=$(printf '%s' "$body" | provision::redacted_answer)
provision::redacted_answer() { provision::without_xtrace provision::_redacted_answer; }
provision::_redacted_answer() {
  local _text _out
  _text=$(cat)
  [[ -n "$_text" ]] || return 0
  _out=$(printf '%s' "$_text" | jq -cs '
    def redact:
      if type == "object" then
        with_entries(
          if .value == null then .
          elif (.key | ascii_downcase | IN("password", "root_password", "secret", "token", "user_data", "authkey")) then .value = "(not shown)"
          elif (.key | ascii_downcase) == "key" and (.value | type) == "string" then .value = "(not shown)"
          else .value |= redact end)
      elif type == "array" then map(redact)
      else . end;
    if length == 1 and (.[0] | type == "object" or type == "array") then .[0] | redact else error("no") end' 2>/dev/null) \
    || _out="(no readable JSON, ${#_text} bytes, not shown)"
  printf '%s\n' "$_out"
}

# --- Host defaults -------------------------------------------------------------------------------
# Shared by provision-hetzner-baremetal.sh and provision-hetzner-cloud.sh, whose postinstall scripts
# embed what the functions below print, and by the procedure for a server that is already running
# (provision skill, "Bring an existing host to the defaults"), which pipes the same text over SSH.
# One source, so a new host and an adjusted old one end up the same.

# An on/off key of env.properties: prints true or false; unset or empty means false. Anything else is
# an error (returns 1), so `UFW_ALLOW_WG1=yes` stops the run instead of silently meaning "off". Like
# TAILSCALE_TAG, the caller unsets the key before it sources the file: an exported value never counts.
# Usage: value=$(provision::host_switch UFW_ALLOW_WG1 [what, for messages]) || exit 1
provision::host_switch() {
  local name="$1" what="${2:-env.properties}"
  local value="${!name:-false}"
  case "$value" in
    true|false) printf '%s\n' "$value" ;;
    *) provision::error "${name} must be true or false; got '${value}' (${what})"; return 1 ;;
  esac
}

# Prints a root shell script (bash) that turns off password login and X11 forwarding in sshd.
# sshd takes the FIRST value it reads for a keyword. Ubuntu's sshd_config includes sshd_config.d/*.conf
# at its top, in lexical order, so a 99-*.conf loses to a drop-in the image or cloud-init ships
# (50-cloud-init.conf can say `PasswordAuthentication yes`). Hence the 00- prefix, and hence the check
# of the values sshd really ends up with (sshd -T) instead of trusting the file.
# KbdInteractiveAuthentication is off too: with UsePAM it is a second way to log in with a password.
# No lockout: nothing is written unless LOGIN_USER already has a key that sshd would accept, nothing
# is reloaded unless `sshd -t` passes and the values are in effect, and otherwise the drop-in goes
# back to what it was and the script exits 1. Safe to run again. PermitRootLogin is left alone.
# Tailscale SSH does not pass through sshd, so it is not affected either way.
# Usage: provision::sshd_hardening_script [LOGIN_USER, default admin]
provision::sshd_hardening_script() {
  local user="${1:-admin}"
  if [[ ! "$user" =~ ^[a-z_][a-z0-9_-]*$ ]]; then
    provision::error "sshd_hardening_script: not a user name: '${user}'"; return 1
  fi
  printf "login_user='%s'\n" "$user"
  cat <<'SSHD_HARDENING_SCRIPT'
drop_in=/etc/ssh/sshd_config.d/00-infra-hardening.conf
say() { echo "[sshd-hardening] $*"; }
refuse() { say "ERROR: $*"; say "Nothing changed: password login stays as it was."; exit 1; }
[ "$(id -u)" = 0 ] || refuse "must run as root"
sshd_bin=$(command -v sshd || echo /usr/sbin/sshd)
[ -x "$sshd_bin" ] || refuse "no sshd on this host"
# sshd -t and -T need this directory; with socket activation it is absent while no sshd runs.
mkdir -p -m 0755 /run/sshd
# The configuration as it applies to a login of $login_user (Match blocks included).
effective() { "$sshd_bin" -T -C "user=$login_user,host=localhost,addr=127.0.0.1" 2>/dev/null; }

# 1. Key login must already work for a user who can log in.
home=$(getent passwd "$login_user" | cut -d: -f6)
[ -n "$home" ] || refuse "no user $login_user"
keys="$home/.ssh/authorized_keys"
ssh-keygen -l -f "$keys" >/dev/null 2>&1 || refuse "$keys holds no valid public key"
# cloud-init leaves root a key whose forced command only says "log in as someone else"; a copy is no way in.
grep -vE '^[^#]*command="' "$keys" | ssh-keygen -l -f - >/dev/null 2>&1 || refuse "every key in $keys has a forced command: no shell login"
# StrictModes: sshd ignores the file when it, .ssh or the home is writable by others or owned by one.
for path in "$home" "$home/.ssh" "$keys"; do
  owner=$(stat -L -c %U "$path"); mode=$(stat -L -c %a "$path")
  [ "$owner" = "$login_user" ] || [ "$owner" = root ] || refuse "$path belongs to $owner: sshd ignores the key"
  [ $(( 0$mode & 022 )) -eq 0 ] || refuse "$path is writable by group or others ($mode): sshd ignores the key"
done
now=$(effective) || refuse "sshd does not accept its current configuration (see: $sshd_bin -t)"
grep -qix 'pubkeyauthentication yes' <<<"$now" || refuse "public key login is off in sshd"
grep -qiE '^authorizedkeysfile (.* )?(\.ssh/authorized_keys|%h/\.ssh/authorized_keys)( |$)' <<<"$now" \
  || refuse "sshd does not read $keys"

# 2. Write the drop-in, keeping the previous one.
mkdir -p /etc/ssh/sshd_config.d
previous=$(mktemp); had=false
if [ -e "$drop_in" ]; then cp -p "$drop_in" "$previous"; had=true; fi
put_back() {
  if $had; then cp -p "$previous" "$drop_in"; else rm -f "$drop_in"; fi
  rm -f "$previous"
}
cat >"$drop_in" <<'SSHD_DROP_IN'
# Managed by infra-skills (provision::sshd_hardening_script). sshd keeps the first value it reads,
# so this file must sort before every other drop-in.
PasswordAuthentication no
KbdInteractiveAuthentication no
X11Forwarding no
SSHD_DROP_IN
chmod 0644 "$drop_in"

# 3. Valid, and in effect? Only then reload.
if ! problem=$("$sshd_bin" -t 2>&1); then
  put_back; refuse "sshd rejects the new configuration: $problem"
fi
now=$(effective)
for want in 'passwordauthentication no' 'kbdinteractiveauthentication no' 'x11forwarding no'; do
  grep -qix "$want" <<<"$now" && continue
  put_back
  refuse "'$want' is not in effect: something sshd reads before $drop_in sets it (does /etc/ssh/sshd_config include sshd_config.d/*.conf at its top?)"
done
rm -f "$previous"
# A reload keeps open sessions. An sshd that is not running reads the file when it starts.
if [ -d /run/systemd/system ]; then
  for unit in ssh sshd; do
    if systemctl is-active --quiet "$unit"; then
      systemctl reload "$unit" || { say "ERROR: systemctl reload $unit failed; the drop-in is in place but not loaded"; exit 1; }
      break
    fi
  done
fi
say "Password login and X11 forwarding are off ($drop_in)."
SSHD_HARDENING_SCRIPT
}

# Prints a root shell script (bash) that closes the Kubernetes NodePort range (30000-32767; TCP, UDP and SCTP) on
# the public interfaces, and keeps k3s down while that is not so.
# Why not UFW: kube-proxy redirects a NodePort in the nat table, before UFW's INPUT rules see the packet, so
# every Service of type NodePort or LoadBalancer answers on the public address whatever `ufw status` says.
# The rule sits in a table of its own, after connection tracking and before that redirect. Only NEW
# connections that arrive on a public interface are dropped: replies to the server's own connections from a
# port in the range pass. Ingress on 80/443 is not affected (it is not in the range), nor are SSH, Tailscale, a
# VLAN or private network interface, and traffic between pods.
#
# What it puts on the host:
#   /usr/local/sbin/infra-nodeport-guard-check   the one check: the loaded rules are right for the public
#                                                interfaces the host has now (provision::nodeport_guard_check)
#   /etc/infra-nodeport-guard.nft                the rules
#   infra-nodeport-guard.service                 loads the rules unless the loaded ones pass the check, and fails
#                                                when they do not pass it after that
#   k3s.service.d, k3s-agent.service.d           a drop-in each: k3s starts after that unit, and only when the
#                                                check passes (ExecStartPre)
# When the check fails, k3s stays down and nothing else does: SSH, Tailscale and the network do not wait for it.
# systemd tries k3s again every 5 seconds, so it comes up by itself once the cause is gone.
# The drop-ins say Wants= and not Requires=: Requires= would stop or restart a running k3s together with the
# guard, and would not look again when k3s restarts later. Reloading, restarting, stopping or replacing the guard
# never touches a running k3s, and never opens the range: the unit has no ExecStop.
#
# Not covered: a change of the interfaces between two checks (nothing watches them: the next start of k3s, a run
# of the provisioner or of the check finds it); a public address on an interface without a default route in the
# main routing table (name it in PUBLIC_INTERFACES); a pod's hostPort, which is published the same way, outside
# the range.
# Ubuntu's nftables.service stays off on purpose: it starts with `flush ruleset`, which removes the rules of UFW,
# Kubernetes and Tailscale.
# The rules are replaced in one nft transaction. Safe to run again. How to repair and to undo it: NodePorts in
# .claude/skills/provision/SKILL.md.
# Usage: provision::nodeport_guard_script ["<interface> ..."]   (separated by spaces or commas)
provision::nodeport_guard_script() {
  local given="${1:-}" dev named="" text
  given="${given//,/ }"
  if [[ ! "$given" =~ ^[A-Za-z0-9._\ -]*$ ]]; then
    provision::error "PUBLIC_INTERFACES must be interface names; got '${1}'"; return 1
  fi
  for dev in $given; do
    case "$dev" in
      lo|tailscale*|wg*|awg*|cni*|flannel*|veth*)
        provision::error "PUBLIC_INTERFACES names ${dev}, which is not a public interface"; return 1 ;;
    esac
    if [[ ${#dev} -gt 15 || "$dev" == [-.]* ]]; then
      provision::error "PUBLIC_INTERFACES: '${dev}' is not an interface name"; return 1
    fi
    named="${named:+$named }${dev}"
  done
  # All of it or nothing: a part of the script must not reach a host.
  text="$(provision::nodeport_guard_text "$named")" || { provision::error "The NodePort guard's script cannot be put together"; return 1; }
  printf '%s\n' "$text"
}

# The text of that script. Fails when a part of it is missing.
# Usage: provision::nodeport_guard_text "<interface> ..."
provision::nodeport_guard_text() {
  cat <<'NODEPORT_GUARD_SCRIPT' || return 1
check=/usr/local/sbin/infra-nodeport-guard-check
rules=/etc/infra-nodeport-guard.nft
unit=/etc/systemd/system/infra-nodeport-guard.service
server_drop_in=/etc/systemd/system/k3s.service.d/infra-nodeport-guard.conf
agent_drop_in=/etc/systemd/system/k3s-agent.service.d/infra-nodeport-guard.conf
temporary=""
state="Nothing changed."
set -f
say() { echo "[nodeport-guard] $*"; }
refuse() {
  say "ERROR: $*"
  say "$state"
  rm -f $temporary
  exit 1
}
# write <target> <mode>: standard input becomes a new file beside the target; its name is left in $new.
write() {
  new=$(mktemp "$1.XXXXXX") || refuse "cannot write beside $1"
  temporary="$temporary $new"
  cat >"$new" || refuse "cannot write $new"
  chmod "$2" "$new" || refuse "cannot set the mode of $new"
}

user=$(id -u) && [ "$user" = 0 ] || refuse "must run as root"
# Here and not in a package list: an installation that an older version began has its package step behind it.
if ! command -v nft >/dev/null; then
  say "Installing nftables"
  export DEBIAN_FRONTEND=noninteractive
  apt-get -o DPkg::Lock::Timeout=600 update </dev/null || refuse "apt-get update failed, and nft is not installed"
  state="The package nftables may be installed now. Nothing else changed."
  apt-get -o DPkg::Lock::Timeout=600 install -y nftables </dev/null || refuse "nftables cannot be installed"
  state="The package nftables was installed. Nothing else changed."
fi
nft_bin=$(command -v nft) || refuse "nft is not installed (package nftables)"

# 1. The check, and from it the public interfaces.
write "$check" 0755 <<'NODEPORT_GUARD_CHECK' || refuse "cannot write the check"
NODEPORT_GUARD_SCRIPT
  provision::nodeport_guard_check "$1" || return 1
  cat <<'NODEPORT_GUARD_SCRIPT'
NODEPORT_GUARD_CHECK
new_check=$new
wanted=$("$new_check" interfaces) || refuse "the public interfaces are not known (see above)"
[ -n "$wanted" ] || refuse "the check names no public interface"
names=""
for dev in $wanted; do names="$names${names:+, }\"$dev\""; done

# 2. The other files, written beside their targets. The first two lines of the rules make loading them again
#    replace the table in one transaction.
mkdir -p "${server_drop_in%/*}" "${agent_drop_in%/*}" || refuse "cannot make the drop-in folders of k3s"
write "$rules" 0644 <<NODEPORT_RULES || refuse "cannot write the rules"
# Managed by infra-skills (provision::nodeport_guard_script): no NodePorts from the Internet.
table inet infra_nodeports
delete table inet infra_nodeports
table inet infra_nodeports {
  chain prerouting {
    type filter hook prerouting priority mangle; policy accept;
    iifname { $names } ct state new meta l4proto { tcp, udp, sctp } th dport 30000-32767 counter drop
  }
}
NODEPORT_RULES
new_rules=$new
write "$unit" 0644 <<NODEPORT_UNIT || refuse "cannot write the unit"
# Managed by infra-skills (provision::nodeport_guard_script).
# It loads $rules only when the loaded rules do not pass the check, and fails when they do not
# pass it after that. Stopping it leaves the rules in place.
[Unit]
Description=Close the Kubernetes NodePort range on the public interfaces
Wants=network-online.target
After=network-online.target

[Service]
Type=oneshot
RemainAfterExit=yes
TimeoutStartSec=60
ExecStart=$check load
ExecReload=$check load

[Install]
WantedBy=multi-user.target
NODEPORT_UNIT
new_unit=$new
for target in "$server_drop_in" "$agent_drop_in"; do
  write "$target" 0644 <<NODEPORT_DROP_IN || refuse "cannot write $target"
# Managed by infra-skills (provision::nodeport_guard_script): no k3s while NodePorts are open to the Internet.
# When this keeps k3s down, run $check: it says why.
[Unit]
Wants=infra-nodeport-guard.service
After=infra-nodeport-guard.service

[Service]
ExecStartPre=$check
NODEPORT_DROP_IN
  if [ "$target" = "$server_drop_in" ]; then new_server_drop_in=$new; else new_agent_drop_in=$new; fi
done
problem=$("$nft_bin" -c -f "$new_rules" 2>&1) || refuse "nft rejects the rules: $problem"

# 3. Load the rules, then put the files in place. When the load fails, the rules and files of before are still there.
problem=$("$nft_bin" -f "$new_rules" 2>&1) || refuse "the rules do not load: $problem"
state="The new rules are loaded now, but may not come back after a reboot."
mv -f "$new_check" "$check" || refuse "cannot write $check"
mv -f "$new_rules" "$rules" || refuse "cannot write $rules"
mv -f "$new_unit" "$unit" || refuse "cannot write $unit"
mv -f "$new_server_drop_in" "$server_drop_in" || refuse "cannot write $server_drop_in"
mv -f "$new_agent_drop_in" "$agent_drop_in" || refuse "cannot write $agent_drop_in"
systemctl daemon-reload || refuse "systemctl daemon-reload failed"
systemctl enable --quiet infra-nodeport-guard.service || refuse "the unit cannot be enabled"
# Reloads an active unit and starts any other. A plain start does nothing when the unit is active.
systemctl reload-or-restart infra-nodeport-guard.service \
  || refuse "the unit's check does not pass (see: systemctl status infra-nodeport-guard)"
systemctl is-enabled --quiet infra-nodeport-guard.service || refuse "the unit is not enabled"

# 4. Report what is loaded, not what was asked for.
state="See: nft list table inet infra_nodeports"
"$check" || refuse "the check does not pass (see above)"
NODEPORT_GUARD_SCRIPT
}

# Prints the check that provision::nodeport_guard_script installs: a program that succeeds only when the loaded
# rules are right for the public interfaces the host has now. The installer, the guard's unit, every start of k3s,
# the last step of the postinstall, a rerun of it and the question over SSH all use this one.
# Public interfaces: those with a default route (IPv4 or IPv6, every nexthop) and a public address, or the ones
# named in PUBLIC_INTERFACES, which must include the former. Whatever cannot be read is a failure, never an answer.
# Usage: provision::nodeport_guard_check "<interface> ..."   (names that provision::nodeport_guard_script accepted)
provision::nodeport_guard_check() {
  cat <<'NODEPORT_GUARD_CHECK_HEAD' || return 1
#!/bin/bash
# Managed by infra-skills (provision::nodeport_guard_check). Usage: infra-nodeport-guard-check [interfaces|load]
# Succeeds only when new connections to the Kubernetes NodePorts are dropped on every public interface this host
# has now. k3s does not start while it fails. With "interfaces" it prints those interfaces and checks no rules.
# With "load" it first loads the rules of /etc/infra-nodeport-guard.nft, but only when none are loaded or the loaded
# ones are wrong. It exits 0 when they are right, 3 when they are wrong and 1 when it cannot tell; for all who call
# it, only 0 is good.
# The way back: NodePorts in .claude/skills/provision/SKILL.md of infra-skills.
NODEPORT_GUARD_CHECK_HEAD
  printf "public_interfaces='%s'\n" "$1" || return 1
  cat <<'NODEPORT_GUARD_CHECK_BODY'
set -uf -o pipefail
export LC_ALL=C
say() { echo "[nodeport-guard] $*" >&2; }
fail() { say "ERROR: $*"; exit 1; }
wrong() { say "ERROR: $*"; exit 3; }
user=$(id -u) && [ "$user" = 0 ] || fail "must run as root"

# 0. "load", for the guard's unit: loaded rules that pass stay as they are, because the file may be older than they
#    are. Wrong ones are replaced by the file's, and then the check decides. No rules yet is normal at boot.
if [ "${1:-}" = load ]; then
  rules=/etc/infra-nodeport-guard.nft
  judged=0
  said=$("$0" 2>&1) || judged=$?
  if [ "$judged" = 0 ]; then
    printf '%s\n' "$said" >&2
    exit 0
  fi
  tables=$(nft list tables inet 2>&1) || fail "the loaded tables cannot be read: $tables"
  if [[ $'\n'"$tables"$'\n' != *$'\ntable inet infra_nodeports\n'* ]]; then
    say "No rules are loaded yet. Loading $rules"
  elif [ "$judged" = 3 ]; then
    say "The loaded rules do not pass (${said#*ERROR: }). Loading $rules"
  else
    # Something could not be read, so nobody can tell whether the loaded rules are right: they stay.
    printf '%s\n' "$said" >&2
    exit 1
  fi
  problem=$(nft -f "$rules" 2>&1) || fail "$rules does not load: $problem"
  exec "$0"
fi

# 1. The public interfaces: a default route leaves there, and they have a public address.
routes=""
for family in 4 6; do
  if found=$(ip "-$family" -o route show default 2>&1); then
    routes="$routes$found
"
  elif [ "$family" = 6 ] && [ -e /proc/net/dev ] && [ ! -e /proc/net/if_inet6 ]; then
    : # a kernel without IPv6
  else
    fail "the default routes of IPv$family cannot be read: $found"
  fi
done
# A route over several links has one "dev" per nexthop. An unreachable default leads nowhere.
candidates=$(printf '%s\n' "$routes" | awk '
  $1 == "default" {
    n = 0
    for (i = 2; i < NF; i++) if ($i == "dev") { print $(i + 1); n++ }
    if (!n) print "(none)"
  }' | sort -u) || fail "the default routes cannot be sorted out"
public=""
left_out=""
for dev in $candidates; do
  case "$dev" in
    lo|tailscale*|wg*|awg*|cni*|flannel*|veth*) left_out="$left_out $dev"; continue ;;
    *[!A-Za-z0-9._-]*) fail "unexpected interface name in the default routes: $dev" ;;
  esac
  addresses=$(ip -o addr show dev "$dev" scope global 2>&1) || fail "the addresses of $dev cannot be read: $addresses"
  kind=$(printf '%s\n' "$addresses" | awk '
    $3 == "inet" && $4 !~ /^(0|10|127)\./ && $4 !~ /^192\.168\./ && $4 !~ /^169\.254\./ \
      && $4 !~ /^172\.(1[6-9]|2[0-9]|3[01])\./ && $4 !~ /^100\.(6[4-9]|[7-9][0-9]|1[01][0-9]|12[0-7])\./ { n++ }
    $3 == "inet6" && $4 !~ /^(f[cd]|fe[89ab]|::)/ { n++ }
    END { print (n ? "public" : "private") }') || fail "the addresses of $dev cannot be sorted out"
  case "$kind" in
    public) public="$public $dev" ;;
    private) left_out="$left_out $dev" ;;
    *) fail "the addresses of $dev cannot be sorted out" ;;
  esac
done
if [ -n "$public_interfaces" ]; then
  for dev in $public; do
    case " $public_interfaces " in
      *" $dev "*) ;;
      *) fail "PUBLIC_INTERFACES leaves out $dev, which has a default route and a public address" ;;
    esac
  done
  for dev in $public_interfaces; do
    link=$(ip -o link show dev "$dev" 2>&1) || fail "PUBLIC_INTERFACES names $dev, and this host has no such interface: $link"
    # nft matches the interface's own name, not an alternative one.
    name=${link#*: }; name=${name%%[:@]*}
    [ "$name" = "$dev" ] || fail "PUBLIC_INTERFACES names $dev, and this host has no such interface (its name is $name)"
  done
  wanted=$public_interfaces
else
  [ -n "$candidates" ] || fail "no default route, so the public interface is unknown (name it: PUBLIC_INTERFACES)"
  [ -n "$public" ] || fail "no interface with a default route has a public address:$left_out (name the public one: PUBLIC_INTERFACES)"
  wanted=$public
fi
if [ "${1:-}" = interfaces ]; then
  [ -n "$public_interfaces" ] || [ -z "$left_out" ] || say "Left out, a default route but no public address:$left_out"
  printf '%s\n' $wanted || fail "cannot write the answer"
  exit 0
fi

# 2. The loaded table, line by line: the guard's chain and its one rule, and nothing else.
loaded=$(nft list table inet infra_nodeports 2>&1) || fail "the rules are not loaded, or cannot be read: $loaded"
part=0
rule=""
while IFS= read -r line; do
  line=${line#"${line%%[![:space:]]*}"}
  case "$part:$line" in
    *:) continue ;;
    "0:table inet infra_nodeports {") ;;
    "1:chain prerouting {") ;;
    "2:type filter hook prerouting priority mangle; policy accept;") ;;
    "2:type filter hook prerouting priority -150; policy accept;") ;;
    "3:iifname "*) rule=$line ;;
    "4:}" | "5:}") ;;
    *) wrong "the loaded table is not the guard's; unexpected: $line" ;;
  esac
  part=$((part + 1))
done <<<"$loaded"
[ "$part" = 6 ] || wrong "the loaded table is not complete: $loaded"
# nft lists a set of one without braces, and protocols as numbers where it knows no names. A name is what the
# installer accepts, in quotes of its own: "eth0,eth1" is one name, and no interface has it.
name='"[A-Za-z0-9._-]+"'
protocol='(tcp|udp|sctp|6|17|132)'
form="^iifname ($name|\{ $name(, $name)* \}) ct state new meta l4proto \{ ($protocol(, $protocol)*) \}"
form="$form th dport 30000-32767 counter packets [0-9]+ bytes [0-9]+ drop\$"
[[ "$rule" =~ $form ]] || wrong "the loaded rule is not the guard's: $rule"
names=${BASH_REMATCH[1]}
protocols=${BASH_REMATCH[3]}
closed=""
for name in ${names//[\{\}\",]/}; do closed="$closed $name"; done
covered=""
for protocol in ${protocols//,/}; do
  case "$protocol" in 6) protocol=tcp ;; 17) protocol=udp ;; 132) protocol=sctp ;; esac
  covered="$covered $protocol"
done
for dev in $wanted; do
  case "$closed " in
    *" $dev "*) ;;
    *) wrong "the loaded rule closes the range on:$closed; wanted: $(echo $wanted)" ;;
  esac
done
for protocol in tcp udp sctp; do
  case "$covered " in
    *" $protocol "*) ;;
    *) wrong "the loaded rule covers these protocols only:$covered" ;;
  esac
done
for dev in $closed; do
  case " $wanted " in
    *" $dev "*) ;;
    *) say "WARNING: the range is closed on $dev too, which is not a public interface now" ;;
  esac
done
say "Ports 30000-32767 (TCP, UDP, SCTP) are closed on$closed."
NODEPORT_GUARD_CHECK_BODY
}

# How far a server's postinstall is, asked on the server: its last line is a reboot, which cuts the connection, so
# the exit code of the ssh that ran it says little. Prints one of
#   complete     the final marker is there, the guard's check passes and its unit is enabled
#   incomplete   no final marker
#   unguarded    the marker is there and the guard was installed, but it does not hold now
#   older        the marker is there and nothing of a guard: a server from before there was one
#   unknown      no answer
# A guard that was added by hand counts: taking away its rules alone gives unguarded, not older.
# Usage: provision::postinstall_state <host> <ssh command and options...>
provision::postinstall_state() {
  local host="$1" user rc; shift
  # Root login is off once the postinstall is complete; before step 4 there may be no admin.
  for user in admin root; do
    rc=0
    "$@" "${user}@${host}" 'sudo sh -c "test -f /etc/infra-postinstall.done || exit 3
      test -e /etc/infra-postinstall.d/02c-nodeport-guard || test -e /etc/systemd/system/infra-nodeport-guard.service || exit 5
      /usr/local/sbin/infra-nodeport-guard-check && systemctl is-enabled --quiet infra-nodeport-guard.service && exit 0
      exit 4"' \
      >/dev/null 2>&1 </dev/null || rc=$?
    case "$rc" in
      0) echo complete; return 0 ;;
      3) echo incomplete; return 0 ;;
      4) echo unguarded; return 0 ;;
      5) echo older; return 0 ;;
    esac
  done
  echo unknown
}

# Returns 1, with the reason and the next step, unless the server's postinstall is complete and its NodePort guard
# holds. Every path of the provisioners passes here before it counts a server as provisioned, also when the
# postinstall ran in an earlier run; so a finished server that does not answer over SSH now fails the run too.
# A server from before the guard gets a warning only: nothing on it changed.
# Sets PROVISION_POSTINSTALL_STATE to every answer at once, for provision::firewall_notice: the run can end while this
# waits. No answer changes nothing that is known.
# Usage: provision::require_postinstall <host> <ssh command and options...>
PROVISION_POSTINSTALL_STATE="" # only what this run sees counts, not the operator's environment
provision::require_postinstall() {
  local host="$1" state tries=0 pause; shift
  # Not "this command": with --wipe it would reinstall the server, and --confirm-server-name answers the question.
  local again="run the provisioner again, without --wipe and --confirm-server-name."
  while :; do
    state="$(provision::postinstall_state "$host" "$@")"
    [[ "$state" == unknown && -n "$PROVISION_POSTINSTALL_STATE" ]] || PROVISION_POSTINSTALL_STATE="$state"
    tries=$((tries + 1)) pause=5
    case "$state" in
      unknown) [[ $tries -lt 3 ]] || break ;;
      # After the reboot SSH answers before the guard's unit has run: that one waits for the network, up to 2 minutes.
      unguarded)
        [[ $tries -gt 1 ]] || provision::info "The NodePort guard does not hold on $host yet; asking again for up to 3 minutes."
        [[ $tries -lt 12 ]] || break
        pause=15 ;;
      *) break ;;
    esac
    sleep "$pause"
  done
  case "$state" in
    complete) return 0 ;;
    older)
      provision::warn "$host was provisioned before the NodePort guard: ports 30000-32767 answer on its public address."
      provision::warn "To close them, see NodePorts in .claude/skills/provision/SKILL.md."
      return 0 ;;
    incomplete)
      provision::error "The postinstall did not complete on $host (see its output above): the server is NOT provisioned."
      provision::error "Fix the cause, then $again It continues at the step that failed."
      provision::error "When SSH is open over Tailscale only by then, run on the host: sudo bash /root/postinstall.sh (or /tmp/postinstall.sh)" ;;
    unguarded)
      provision::error "The NodePort guard does not hold on $host: ports 30000-32767 may answer on its public address, now or"
      provision::error "after a reboot, and k3s may not start there. The reason, on the host:"
      provision::error "  sudo /usr/local/sbin/infra-nodeport-guard-check; systemctl is-enabled infra-nodeport-guard"
      provision::error "Rules gone or unit disabled:"
      provision::error "  sudo systemctl enable infra-nodeport-guard; sudo systemctl reload-or-restart infra-nodeport-guard"
      provision::error "Interfaces changed or a file gone: install the guard again (NodePorts in"
      provision::error ".claude/skills/provision/SKILL.md). Then $again" ;;
    *)
      provision::error "$host does not answer over SSH, so nobody can tell whether its postinstall completed: NOT counted as provisioned."
      provision::error "When the host can be reached, $again" ;;
  esac
  return 1
}

# Whether a server is in the tailnet, asked on the server itself: a device's name in the tailnet does not tell, an
# earlier server can have had the same one. Prints one of
#   <100.x address>   logged in, with this address
#   absent            Tailscale is not installed, or logged out
#   unknown           no answer, or Tailscale is in another state (stopped, still starting, its daemon down)
# Usage: provision::tailscale_state <ssh command, options and user@host...>
provision::tailscale_state() {
  local out
  out="$("$@" 'command -v tailscale >/dev/null 2>&1 || { echo absent; exit 0; }
    if tailscale status --peers=false >/dev/null 2>&1; then tailscale ip -4; exit; fi
    tailscale status --json --peers=false 2>/dev/null | grep "\"BackendState\": *\"NeedsLogin\"" >/dev/null && echo absent' \
    2>/dev/null </dev/null)" || out=""
  out="${out%%$'\n'*}"
  if [[ "$out" == absent || "$out" =~ ^100\.[0-9]+\.[0-9]+\.[0-9]+$ ]]; then echo "$out"; else echo unknown; fi
}

# Makes the name of a server that is not logged in free in the tailnet: later lookups go by name. Deletes the devices
# with this name that are not connected, which earlier servers left. One that is connected, or of which the tailnet does
# not say that it is not, can be a server that is running, and with its firewall on that server is reached over Tailscale
# only: then nothing is deleted at all. A server that was wiped or logged out just now can still be shown as connected,
# so this asks again for 2 minutes. One answer serves both for the decision and for the devices to delete.
# Sets PROVISION_TAILSCALE_NAME_FREE: true when no device has the name any more, so that a device which has it later is
# this server; false also without a readable API token, when nothing can be listed or deleted (returns 0 then).
# Returns 1, with the reason and the next step, when a device is connected, the list cannot be read, or a device cannot
# be deleted.
# Usage: provision::tailscale_free_name <hostname>
# shellcheck disable=SC2034  # PROVISION_TAILSCALE_NAME_FREE is read by the caller
provision::tailscale_free_name() {
  local hostname="$1" tailnet devices list running="" gone="" connected line kept="" asked=0 unread=0
  local again="run the provisioner again, without --wipe and --confirm-server-name."
  PROVISION_TAILSCALE_NAME_FREE=false
  tailscale::read_api_token 2>/dev/null || return 0
  tailnet="$(tailscale::get_tailnet)"
  [[ -n "$tailnet" && "$tailnet" != tailnet ]] || tailnet="-"
  while :; do
    asked=$((asked + 1))
    devices="$(tailscale::api GET "/tailnet/${tailnet}/devices" 2>/dev/null)" || devices=""
    # "list", then a line "<true|false: can be connected> <id> (<addresses>)" per device with this name. Nothing when this
    # is no list of devices, or a record has neither another name nor an id to delete it by. A record with an id and
    # without a hostname, or with an empty one, counts as another device: the API does not promise a hostname for devices
    # that are shared in. The ids to delete are read from these lines, so nothing else may get into them: an id is letters,
    # digits, "_" and "-", and whatever does not look like an address is left out.
    list="$(jq -r --arg h "$hostname" 'if (.devices | type) == "array" and all(.devices[]; type == "object"
          and ((.hostname | type == "string" and . != "" and . != $h) or (.id | type == "string" and test("\\A[A-Za-z0-9_-]+\\z"))))
        then "list", (.devices[] | select(.hostname == $h)
          | "\(.connectedToControl != false) \(.id) (\([.addresses[]? | strings | select(test("\\A[0-9A-Fa-f.:]+\\z"))] | join(", ")))")
        else error("no list") end' 2>/dev/null <<<"$devices")" || list=""
    if [[ -z "$list" ]]; then
      unread=$((unread + 1))
      [[ $unread -lt 3 ]] || break
    else
      unread=0
      running="" gone=""
      while read -r connected line; do
        case "$connected" in
          true) running+="${running:+$'\n'}$line" ;;
          false) gone+="${gone:+$'\n'}$line" ;;
        esac
      done <<<"$list"
      [[ -n "$running" ]] || break
      [[ $asked -lt 13 ]] || break
      [[ $asked -gt 1 ]] || provision::info "A tailnet device named $hostname is connected; asking again for up to 2 minutes, in case its server has just gone."
    fi
    sleep 10
  done
  if [[ -z "$list" ]]; then
    provision::error "The list of tailnet devices cannot be read, so nobody can tell whether another server that is running has the name $hostname."
    provision::error "The postinstall did not start, and no device was deleted."
    provision::error "Check the API token (envs/shared/secrets.plain/tailscale-api-key.txt) and https://status.tailscale.com. Then $again"
    return 1
  fi
  if [[ -n "$running" ]]; then
    provision::error "The tailnet has a connected device with the name $hostname already, and it can be a server that is running:"
    while IFS= read -r line; do provision::error "  $line"; done <<<"$running"
    provision::error "The postinstall did not start, and no device was deleted."
    provision::error "When it is a running server, give one of the two another name. The running one, on that server:"
    provision::error "  sudo tailscale set --hostname=<another name>"
    provision::error "Or the new one: another HOSTNAME in its env.properties."
    provision::error "When its server is gone, or it is an earlier login of the server that is being set up, remove the device in the"
    provision::error "Tailscale admin console. Then $again"
    return 1
  fi
  while IFS= read -r line; do
    [[ -n "$line" ]] || continue
    tailscale::delete_device "${line%% *}" </dev/null || kept+="${kept:+$'\n'}$line"
  done <<<"$gone"
  if [[ -n "$kept" ]]; then
    # Going on would leave two devices with this name, and later lookups by name would find the old one, or neither.
    provision::error "The tailnet still has a device named $hostname, which an earlier server left and which could not be deleted:"
    while IFS= read -r line; do provision::error "  $line"; done <<<"$kept"
    provision::error "The postinstall did not start. Remove the device in the Tailscale admin console, or check that the API token may"
    provision::error "delete devices. Then $again"
    return 1
  fi
  PROVISION_TAILSCALE_NAME_FREE=true
}

# Before the postinstall runs, also again on an unfinished server. A server that is not logged in: makes its name free in
# the tailnet, see provision::tailscale_free_name. A server that is in the tailnet already: deletes nothing, and names
# the other devices with its name, because one of them can be a server that is alive. Sets PROVISION_NEEDS_AUTHKEY: true
# when the server has to log in, false when it is in the tailnet already. Returns 1, with the reason and the next step,
# when nobody can tell which device is the server's own (nothing is deleted then), or when its name is not free.
# Uses the tailscale:: functions of the provisioner that calls it; they hold the API key, so call it with xtrace off.
# Usage: provision::tailscale_cleanup <hostname> <ssh command, options and user@host...>
# shellcheck disable=SC2034  # PROVISION_NEEDS_AUTHKEY is read by the caller
provision::tailscale_cleanup() {
  local hostname="$1" own tries=0 tailnet devices others other; shift
  local again="run the provisioner again, without --wipe and --confirm-server-name."
  PROVISION_NEEDS_AUTHKEY=true PROVISION_TAILSCALE_NAME_FREE=false
  while :; do
    own="$(provision::tailscale_state "$@")"
    tries=$((tries + 1))
    [[ "$own" == unknown && $tries -lt 3 ]] || break
    sleep 5
  done
  case "$own" in
    absent) provision::tailscale_free_name "$hostname"; return ;;
    unknown)
      provision::error "Nobody can tell whether $hostname is in the tailnet already, so none of its devices was deleted and the setup did not start."
      provision::error "Look on the server: sudo systemctl status tailscaled; tailscale status"
      provision::error "When it is logged in, or says that it is logged out, $again"
      return 1 ;;
  esac
  PROVISION_NEEDS_AUTHKEY=false
  tailnet="$(tailscale::get_tailnet)"
  [[ -n "$tailnet" && "$tailnet" != tailnet ]] || tailnet="-"
  devices="$(tailscale::api GET "/tailnet/${tailnet}/devices" 2>/dev/null)" || devices=""
  if ! jq -e '.devices | type == "array"' >/dev/null 2>&1 <<<"$devices"; then
    provision::warn "$hostname is in the tailnet as $own, but the list of devices cannot be read: devices of earlier servers with this name stay."
    return 0
  fi
  others="$(jq -r --arg own "$own" --arg h "$hostname" '.devices[] | select(.hostname == $h)
    | select((.addresses // []) | index($own) | not) | "\(.id) (\((.addresses // []) | join(", ")))"' <<<"$devices")"
  if ! jq -e --arg own "$own" 'any(.devices[]; (.addresses // []) | index($own))' >/dev/null <<<"$devices"; then
    provision::error "$hostname says it is in the tailnet as $own, but the tailnet has no such device: it was deleted, or the server is in"
    provision::error "another tailnet than the one of the API key. The setup did not start, and no device was deleted."
    provision::error "On the server, over its public address: sudo tailscale logout"
    provision::error "Then $again It logs the server in anew."
    if [[ -n "$others" ]]; then
      provision::error "That run first deletes the other tailnet devices named $hostname that are not connected, and stops while one is. Now:"
      while IFS= read -r other; do provision::error "  $other"; done <<<"$others"
      provision::error "When one of them belongs to a server that is alive, also one that is switched off now, give that server another"
      provision::error "name first, on that server: sudo tailscale set --hostname=<another name>"
    fi
    return 1
  fi
  while IFS= read -r other; do
    [[ -n "$other" ]] || continue
    provision::warn "Another tailnet device is named $hostname too: $other. It was not deleted."
    provision::warn "If it belongs to a server that is gone, remove it in the Tailscale admin console."
  done <<<"$others"
  provision::info "$hostname is in the tailnet already, as $own: that device stays, and no auth key is needed."
}

# Whether this computer can log in over Tailscale to a server that is in the tailnet already. Sets
# PROVISION_TAILSCALE_LOGIN to the server's own Tailscale address when admin (root, while there is no admin yet) can log
# in there and reaches this very server: the same boot id as over the connection that is given. Otherwise it is empty,
# and the postinstall does not switch UFW on. Never fails.
# Usage: provision::tailscale_login <ssh command, options and user@host...>
# shellcheck disable=SC2034  # PROVISION_TAILSCALE_LOGIN is read by the caller
provision::tailscale_login() {
  local own here there user try
  local ask='id -u admin >/dev/null 2>&1 && u=admin || u=root; echo "$u $(cat /proc/sys/kernel/random/boot_id)"'
  PROVISION_TAILSCALE_LOGIN=""
  own="$(provision::tailscale_state "$@")"
  [[ "$own" == 100.* ]] || return 0
  here="$("$@" "$ask" 2>/dev/null </dev/null)" || here=""
  user="${here%% *}"
  if [[ "$here" == *" "?* ]]; then
    for try in 1 2 3; do
      there="$("${@:1:$#-1}" "$user@$own" "$ask" 2>/dev/null </dev/null)" || there=""
      if [[ "$there" == "$here" ]]; then PROVISION_TAILSCALE_LOGIN="$own"; return 0; fi
      [[ $try == 3 ]] || sleep 5
    done
  fi
  provision::warn "This computer cannot log in to the server over Tailscale (${user:-admin}@$own), so this run does not switch its firewall on."
}

# The last lines of a provisioning run: silent when the server's firewall is on. UFW lets SSH in over Tailscale only, so
# the postinstall leaves it off when the server is not in the tailnet, when this computer cannot log in there, or when a
# rerun logged the server in anew. An answer that takes longer than 30 seconds does not count, nor does "active" from a
# login that ended with an error.
# It tells how to switch UFW on by hand only when PROVISION_POSTINSTALL_STATE says that the postinstall is complete
# (complete, unguarded, older). When it is incomplete, unknown or not asked yet, the rules that let SSH in may be missing.
# Usage: provision::firewall_notice <hostname> <tailscale tag or ""> <worker mode: true|false> <ssh command, options and admin@host...>
provision::firewall_notice() {
  local hostname="$1" tag="$2" worker="$3" out asked late rc=0 complete=false; shift 3
  case "${PROVISION_POSTINSTALL_STATE:-}" in complete|unguarded|older) complete=true ;; esac
  # A login that waits for a browser must not hold up the end of the run; macOS has no timeout(1).
  out="$({ "$@" 'sudo env LC_ALL=C ufw status' </dev/null & asked=$!
    { trap 'kill $!; exit' TERM; command sleep 30 & wait; kill "$asked"; } >/dev/null & late=$!
    wait "$asked"; rc=$?; kill "$late"; exit "$rc"; } 2>/dev/null)" || rc=$?
  case "$rc $out" in
    "0 "*"Status: active"*) return 0 ;;
    *"Status: inactive"*)
      provision::warn "NOT FINISHED: the firewall (UFW) of $hostname is OFF. SSH, the Kubernetes API and whatever else listens there"
      if ! $complete; then
        provision::warn "can be reached from the Internet."
        provision::_finish_first
        return 0
      fi
      provision::warn "can be reached from the Internet. It stays off until you can log in over Tailscale, because it would lock you out. Next:"
      provision::warn "  1. On the server, unless 'tailscale status' shows that it is logged in:"
      provision::warn "     sudo tailscale up --ssh --hostname $hostname --accept-routes${tag:+ --advertise-tags=$tag}"
      provision::warn "  2. On this computer, check that this login works: ssh admin@<the address that 'tailscale ip -4' prints there>"
      provision::warn "  3. Only then, on the server: sudo ufw --force enable && sudo systemctl enable ufw"
      if [[ "$worker" != true ]]; then
        provision::warn "  4. The Kubernetes API then answers over Tailscale only. On the server, add that address under tls-san: in"
        provision::warn "     /etc/rancher/k3s/config.yaml, then: sudo systemctl restart k3s. Then run the provisioner again for a new kubeconfig."
      fi
      provision::warn "The next run goes without --wipe, --confirm-server-name and --skip-tailscale. It needs a readable Tailscale API token"
      provision::warn "(envs/shared/secrets.plain/tailscale-api-key.txt): see \"Firewall off\" in .claude/skills/provision/SKILL.md." ;;
    *)
      provision::warn "NOT CHECKED: nobody can tell whether the firewall (UFW) of $hostname is on."
      if ! $complete; then provision::_finish_first; return 0; fi
      provision::warn "Look on the server: sudo ufw status. When it is inactive, see \"Firewall off\" in .claude/skills/provision/SKILL.md." ;;
  esac
}
provision::_finish_first() { # the end of the notice while nobody knows that the postinstall is complete
  provision::warn "Do not switch it on by hand now: this run did not see that the postinstall is complete, so the rules that let you in"
  provision::warn "may be missing. Fix what the messages above name, if any, then run the provisioner again, without --wipe and"
  provision::warn "--confirm-server-name. It continues a postinstall that is not complete. When it stops because it cannot log in as root"
  provision::warn "any more, log in as admin and run on the server: sudo bash /root/postinstall.sh (bare metal set up as admin:"
  provision::warn "/tmp/postinstall.sh), then run the provisioner again. Its last lines say so when the firewall is still off:"
  provision::warn "see \"Firewall off\" in .claude/skills/provision/SKILL.md."
}

# From here on the firewall notice is the end of this script, once, however it ends: also when a later step fails, or for
# Ctrl-C. The exit status stays what it was. An EXIT trap that is there already runs first. A second call, when a better
# address is known, only changes what the notice asks. Ctrl-C does not stop the notice itself: it has its own time limit.
# When Ctrl-C stops a function that was called with 2>/dev/null, bash 3.2 runs the trap with that redirection still in
# place. So the first call, which must not be inside one, keeps stderr as descriptor 200, and the trap takes it back. 200:
# the scripts use 3 to 9, bash puts its own copies at the lowest free number from 10 on, and macOS allows 256 by default.
# Usage: provision::notice_at_exit <arguments of provision::firewall_notice>
provision::notice_at_exit() {
  PROVISION_NOTICE=("$@")
  [[ "$(trap -p EXIT)" != *provision::_notice_on_exit* ]] || return 0
  PROVISION_NOTICE_EXIT=$(trap -p EXIT)
  if exec 200>&2; then PROVISION_NOTICE_STDERR=true; else PROVISION_NOTICE_STDERR=false; fi
  trap provision::_notice_on_exit EXIT
}
provision::_notice_on_exit() {
  local _rc=$?
  trap '' INT
  set +e
  if $PROVISION_NOTICE_STDERR; then exec 2>&200 200>&-; fi
  if [[ -n "$PROVISION_NOTICE_EXIT" ]]; then
    eval "set -- $PROVISION_NOTICE_EXIT"   # trap -- '<command>' EXIT
    if provision::_return "$_rc"; then eval "$3"; else eval "$3"; fi
  fi
  provision::firewall_notice "${PROVISION_NOTICE[@]}"
  exit "$_rc"
}

# The Kubernetes API audit log (env.properties K3S_AUDIT_LOG=true, off by default).
# Two levels only, None and Metadata: who did what to which object, when and with what result. The
# policy never records a request or response body, so no Secret, ConfigMap or token content is ever
# written. Rules are tried in order and the first match wins.
# What metadata does hold is the request URI: the command line of a `kubectl exec` is part of it.
# The log is /var/lib/rancher/k3s/server/logs/audit.log, root-only. Its size is capped by the API
# server itself: 100 MB per file, 9 rotated files, so about 1 GB; files older than 30 days go.
provision::k3s_audit_policy() {
  cat <<'AUDIT_POLICY'
# Managed by infra-skills (provision::k3s_audit_policy). Levels None and Metadata only: a body
# (Request, RequestResponse) would put Secrets and tokens into the log. The first match wins.
# The API server does not start with a policy it cannot parse.
apiVersion: audit.k8s.io/v1
kind: Policy
omitStages:
  - RequestReceived
rules:
  # Health checks, metrics and API discovery.
  - level: None
    nonResourceURLs: ["/healthz*", "/livez*", "/readyz*", "/metrics*", "/version*", "/openapi*", "/api", "/api/*", "/apis", "/apis/*"]
  # The kubelets and the control plane read constantly, Secrets included.
  - level: None
    userGroups: ["system:nodes"]
    verbs: ["get", "list", "watch"]
  - level: None
    users: ["system:apiserver", "system:kube-controller-manager", "system:kube-scheduler", "system:k3s-controller", "system:k3s-supervisor"]
    verbs: ["get", "list", "watch"]
  # Anyone else who reads a Secret, or opens a shell or a tunnel into a pod (some clients use GET).
  - level: Metadata
    resources:
      - group: ""
        resources: ["secrets", "pods/exec", "pods/attach", "pods/portforward", "pods/ephemeralcontainers", "nodes/proxy", "pods/proxy", "services/proxy"]
  # All other reads.
  - level: None
    verbs: ["get", "list", "watch"]
  # Writes that happen all the time and say nothing: leader election, events, "may I" questions.
  - level: None
    resources:
      - group: "coordination.k8s.io"
        resources: ["leases"]
      - group: ""
        resources: ["events"]
      - group: "events.k8s.io"
        resources: ["events"]
      - group: "authentication.k8s.io"
        resources: ["tokenreviews"]
      - group: "authorization.k8s.io"
  # Status updates of the kubelets and the control plane.
  - level: None
    userGroups: ["system:nodes", "system:serviceaccounts:kube-system"]
    resources:
      - group: ""
        resources: ["*/status"]
      - group: "apps"
        resources: ["*/status"]
      - group: "batch"
        resources: ["*/status"]
      - group: "discovery.k8s.io"
        resources: ["endpointslices"]
  # Every other write.
  - level: Metadata
AUDIT_POLICY
}

# Prints a root shell script (bash) that writes the audit policy and the k3s drop-in that turns the
# log on. It does not (re)start k3s; the log begins with the next start. The drop-in is the switch:
# without /etc/rancher/k3s/config.yaml.d/20-infra-audit.yaml k3s starts as it did before.
provision::k3s_audit_files_script() {
  cat <<'AUDIT_FILES_HEAD'
umask 077
mkdir -p /etc/rancher/k3s/config.yaml.d /var/lib/rancher/k3s/server/logs
chmod 0700 /var/lib/rancher/k3s/server/logs
cat >/etc/rancher/k3s/audit-policy.yaml <<'AUDIT_POLICY_FILE'
AUDIT_FILES_HEAD
  provision::k3s_audit_policy
  cat <<'AUDIT_FILES_TAIL'
AUDIT_POLICY_FILE
cat >/etc/rancher/k3s/config.yaml.d/20-infra-audit.yaml <<'AUDIT_K3S_FILE'
# Managed by infra-skills (provision::k3s_audit_files_script): the Kubernetes API audit log. Remove this
# file and restart k3s to turn it off. "+" adds to the kube-apiserver-arg list of config.yaml.
kube-apiserver-arg+:
  - "audit-policy-file=/etc/rancher/k3s/audit-policy.yaml"
  - "audit-log-path=/var/lib/rancher/k3s/server/logs/audit.log"
  - "audit-log-maxsize=100"
  - "audit-log-maxbackup=9"
  - "audit-log-maxage=30"
AUDIT_K3S_FILE
AUDIT_FILES_TAIL
}
