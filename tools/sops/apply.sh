#!/usr/bin/env bash
# Apply the Kubernetes Secret manifests of an environment to the CURRENT kubectl context.
#
# Source of truth is envs/<ENV>/secrets.sops (the committed, age-encrypted set). It is
# decrypted into a private temp dir and applied from there; envs/<ENV>/secrets.plain is
# only a working copy. When both exist the script compares them and warns about
#   - plaintext files with no encrypted counterpart (not applied: they were never
#     committed -- run tools/sops/encrypt.sh <ENV> <file>), and
#   - plaintext files whose values differ from the encrypted ones (encrypted wins).
# That ordering exists because a stale secrets.plain once shadowed the committed set:
# it lacked nine committed files and still carried five for an app that no longer existed.
#
# Usage:
#   tools/sops/apply.sh [--plain] [--dry-run] <ENV> [FILE]
#     FILE       basename (e.g. mysecret.yaml) to apply only that file
#     --plain    apply secrets.plain instead (write-first workflow: you just created a
#                secret and have not encrypted it yet)
#     --dry-run  kubectl apply --dry-run=client; nothing reaches the cluster
# Examples:
#   tools/sops/apply.sh prod
#   tools/sops/apply.sh shared cloudflare.yaml
#   tools/sops/apply.sh --plain cit new-app-secret.yaml
set -uo pipefail

REPO_ROOT="$(cd "$(dirname "$0")"/../.. && pwd)"
# shellcheck disable=SC1091
source "$REPO_ROOT/tools/provision-common.sh"
ENVS_ROOT=$(provision::envs_root)

USE_PLAIN=0; DRY_RUN=""; ENV_NAME=""; FILE_NAME=""
for arg in "$@"; do
  case "$arg" in
    --plain)   USE_PLAIN=1 ;;
    --dry-run) DRY_RUN="--dry-run=client" ;;
    -h|--help) sed -n '2,22p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) if [[ -z "$ENV_NAME" ]]; then ENV_NAME="$arg"; elif [[ -z "$FILE_NAME" ]]; then FILE_NAME="$arg"; else
         echo "Error: unexpected argument '$arg'" >&2; exit 1; fi ;;
  esac
done
DOING="Applying"
[[ -z "$DRY_RUN" ]] || DOING="Dry run, not applying:"
[[ -n "$ENV_NAME" ]] || { echo "Usage: $0 [--plain] [--dry-run] <ENV> [FILE]" >&2; exit 1; }
command -v kubectl >/dev/null 2>&1 || { echo "Error: kubectl not found in PATH." >&2; exit 1; }

PLAINTEXT_DIR="$ENVS_ROOT/$ENV_NAME/secrets.plain"
ENCRYPTED_DIR="$ENVS_ROOT/$ENV_NAME/secrets.sops"
has_yaml() { compgen -G "$1/*.y*ml" >/dev/null 2>&1; }

# Normalised value view of a Secret manifest, so formatting differences (data vs
# stringData, key order, comments) do not count as drift -- only values do. They are compared as base64.
# A key that is in both counts with its value under stringData, which is the one Kubernetes takes.
# Fails, without a message (jq's quotes the value), for a file that is not YAML or has a value under
# data that is not base64.
secret_values() {
  yq -o=json '.' "$1" 2>/dev/null | jq -S '{name: .metadata.name, ns: (.metadata.namespace // "default"),
    v: (((.data // {}) | map_values((. // "") | gsub("\\s"; "")
          | if test("^([A-Za-z0-9+/]{4})*([A-Za-z0-9+/]{2}==|[A-Za-z0-9+/]{3}=)?$") then . else error("not base64") end))
      + ((.stringData // {}) | map_values(if type == "string" then @base64 else {plain: .} end)))}' 2>/dev/null
}

# same_values <plaintext file> <decrypted file>: 0 when both hold the same values, 1 when they differ, 2
# when the plaintext file cannot be read for the comparison, 3 when the decrypted one cannot. Without
# xtrace: it handles the values.
same_values() { provision::without_xtrace _same_values "$@"; }
_same_values() {
  local plain encrypted
  plain=$(secret_values "$1") || return 2
  encrypted=$(secret_values "$2") || return 3
  [[ "$plain" == "$encrypted" ]]
}

# kubectl's error can quote the Secret that it rejects, so its text is not shown: apply_failure
# <text> says which files and objects it names and what kind of failure it is.
apply_failure() {
  local text="$1" f files="" objects kinds=""
  echo "Error: kubectl apply failed (kubectl's error is not shown, it can hold the secrets)." >&2
  for f in "${manifests[@]}"; do
    [[ "$text" != *"/${f##*/}"* ]] || files+=" ${f##*/}"
  done
  objects=$(grep -oE '[A-Za-z.]+ "[a-z0-9.-]+" (is invalid|is forbidden|not found)|(^|, )Name: "[a-z0-9.-]+", Namespace: "[a-z0-9.-]*"' <<< "$text" \
    | sed -E 's/^([A-Za-z.]+) "([a-z0-9.-]+)" .*$/\1 \2/; s/^(, )?Name: "([a-z0-9.-]+)", Namespace: "([a-z0-9.-]*)"$/\3\/\2/' \
    | sort -u | paste -sd, - | sed 's/,/, /g')
  kind_if() { if grep -qiE "$1" <<< "$text"; then kinds+="${kinds:+; }$2"; fi; }
  kind_if 'unable to connect|connection refused|was refused|no such host|i/o timeout|TLS handshake' "the cluster does not answer"
  kind_if 'must be logged in|unauthorized' "the login is not accepted"
  kind_if '^Error from server \(Forbidden\)' "not allowed (Forbidden)"
  kind_if '^Error from server \(NotFound\)' "not found (a namespace, or a kind without its CRD)"
  kind_if 'no matches for kind' "a kind that the cluster does not know (its CRD is not installed)"
  kind_if 'no objects passed' "no manifest in the file"
  kind_if 'illegal base64' "a value under 'data' is not base64"
  kind_if 'cannot unmarshal' "a value of the wrong type (quote numbers, true and false)"
  kind_if 'error parsing|error converting YAML|yaml: ' "not valid YAML"
  kind_if 'error validating|unknown field|apiVersion not set|kind not set' "the manifest does not pass validation"
  kind_if '" is invalid: |field is immutable' "a field that the API server refuses"
  kind_if '^Error from server \((BadRequest|Conflict|InternalError|Timeout|ServiceUnavailable|TooManyRequests)\)' "an error of the API server"
  echo "       File(s):   ${files:- kubectl names none}" >&2
  [[ -z "$objects" ]] || echo "       Object(s):  ${objects}" >&2
  echo "       Kind:       ${kinds:-not recognised}" >&2
  echo "       To see kubectl's own text, apply that file by hand in a private terminal." >&2
}

# apply_secrets: kubectl apply of $apply_target. What was applied goes to stdout as it comes; kubectl's
# messages are caught, and of those only the harmless one about a missing annotation is shown.
apply_secrets() { provision::without_xtrace _apply_secrets; }
_apply_secrets() {
  local text rc=0 outcome="The secrets are applied."
  [[ -z "$DRY_RUN" ]] || outcome="Dry run: nothing was applied."
  # shellcheck disable=SC2086
  { text=$(kubectl apply $DRY_RUN -f "$apply_target" 2>&1 >&3 3>&-) || rc=$?; } 3>&1
  if (( rc )); then apply_failure "$text"; return 1; fi
  [[ -n "$text" ]] || return 0
  local known='^Warning: resource [a-z0-9./-]+ is missing the kubectl\.kubernetes\.io/last-applied-configuration annotation'
  grep -E "$known" <<< "$text" >&2
  if grep -qvE "$known|^$" <<< "$text"; then
    echo "Warning: kubectl gave a message that is not shown here, it can hold the secrets. ${outcome}" >&2
  fi
  return 0
}

apply_target=""
tmp_dir=""
manifest_dir=""
cleanup() {
  if [[ -n "$tmp_dir" ]]; then rm -rf "$tmp_dir"; fi
  if [[ -n "$manifest_dir" ]]; then rm -rf "$manifest_dir"; fi
}
trap cleanup EXIT

# private_dir: the name of a new folder that only this user can read. The script runs without errexit,
# and an empty name would send the decrypted files to secrets.plain/ or to the root folder.
private_dir() {
  local dir
  if dir="$(mktemp -d -t sops-apply-XXXXXX)" && [[ -n "$dir" && -d "$dir" ]] && chmod 700 "$dir"; then
    printf '%s\n' "$dir"
  else
    echo "Error: mktemp could not make a private folder for the decrypted secrets; nothing was applied." >&2
    return 1
  fi
}

if [[ "$USE_PLAIN" -eq 1 ]]; then
  [[ -d "$PLAINTEXT_DIR" ]] || { echo "Error: --plain given but $PLAINTEXT_DIR does not exist" >&2; exit 1; }
  if [[ -n "$FILE_NAME" ]]; then
    apply_target="$PLAINTEXT_DIR/$FILE_NAME"
    [[ -f "$apply_target" ]] || { echo "Error: $apply_target not found" >&2; exit 1; }
  else
    has_yaml "$PLAINTEXT_DIR" || { echo "Error: no YAML in $PLAINTEXT_DIR" >&2; exit 1; }
    apply_target="$PLAINTEXT_DIR"
  fi
  echo "$DOING PLAINTEXT secrets from $PLAINTEXT_DIR (--plain). Encrypt and commit them afterwards."

elif [[ -d "$ENCRYPTED_DIR" ]] && has_yaml "$ENCRYPTED_DIR"; then
  command -v sops >/dev/null 2>&1 || { echo "Error: sops not installed but encrypted secrets present: $ENCRYPTED_DIR" >&2; exit 1; }
  tmp_dir="$(private_dir)" || exit 1
  if [[ -n "$FILE_NAME" ]]; then
    [[ -f "$ENCRYPTED_DIR/$FILE_NAME" ]] || {
      if [[ -f "$PLAINTEXT_DIR/$FILE_NAME" ]]; then
        echo "Error: $FILE_NAME exists only in secrets.plain (never encrypted/committed)." >&2
        echo "       Either: tools/sops/encrypt.sh $ENV_NAME $FILE_NAME   or apply it with --plain." >&2
      else
        echo "Error: $FILE_NAME not found in $ENCRYPTED_DIR" >&2
      fi; exit 1; }
    "$REPO_ROOT/tools/sops/decrypt.sh" --force "$ENV_NAME" "$FILE_NAME" "$tmp_dir" >/dev/null || { echo "Error: decrypt failed" >&2; exit 1; }
    apply_target="$tmp_dir/$FILE_NAME"
  else
    "$REPO_ROOT/tools/sops/decrypt.sh" --force "$ENV_NAME" "$tmp_dir" >/dev/null || { echo "Error: decrypt failed" >&2; exit 1; }
    apply_target="$tmp_dir"
  fi
  echo "$DOING secrets decrypted from $ENCRYPTED_DIR"

  # Drift report against the plaintext working copy, if there is one.
  if [[ -d "$PLAINTEXT_DIR" ]]; then
    unencrypted=(); differing=(); unknown=()
    for p in "$PLAINTEXT_DIR"/*.y*ml; do
      [[ -f "$p" ]] || continue
      b="$(basename "$p")"
      [[ -n "$FILE_NAME" && "$b" != "$FILE_NAME" ]] && continue
      if [[ ! -f "$ENCRYPTED_DIR/$b" ]]; then unencrypted+=("$b"); continue; fi
      [[ -f "$tmp_dir/$b" ]] || continue
      rc=0; same_values "$p" "$tmp_dir/$b" || rc=$?
      case "$rc" in
        0) ;;
        1) differing+=("$b") ;;
        2) unknown+=("$b (the copy in secrets.plain)") ;;
        *) unknown+=("$b (the encrypted one)") ;;
      esac
    done
    if (( ${#unencrypted[@]} )); then
      echo "WARNING: in secrets.plain but never encrypted -> NOT applied:" >&2
      printf '         %s\n' "${unencrypted[@]}" >&2
      echo "         tools/sops/encrypt.sh $ENV_NAME <file>   (or apply with --plain)" >&2
    fi
    if (( ${#differing[@]} )); then
      echo "WARNING: plaintext values differ from the encrypted (applied) ones:" >&2
      printf '         %s\n' "${differing[@]}" >&2
      echo "         refresh the working copy: tools/sops/decrypt.sh --force $ENV_NAME" >&2
    fi
    if (( ${#unknown[@]} )); then
      echo "WARNING: could not be compared, so plaintext and encrypted values may differ" >&2
      echo "         (not valid YAML, or a value under 'data' that is not base64):" >&2
      printf '         %s\n' "${unknown[@]}" >&2
    fi
  fi

elif [[ -d "$PLAINTEXT_DIR" ]] && has_yaml "$PLAINTEXT_DIR"; then
  echo "No encrypted secrets for '$ENV_NAME'; applying plaintext from $PLAINTEXT_DIR${DRY_RUN:+ (dry run: nothing is applied)} (encrypt them: tools/sops/encrypt.sh $ENV_NAME)"
  if [[ -n "$FILE_NAME" ]]; then
    apply_target="$PLAINTEXT_DIR/$FILE_NAME"
    [[ -f "$apply_target" ]] || { echo "Error: $apply_target not found" >&2; exit 1; }
  else
    apply_target="$PLAINTEXT_DIR"
  fi

else
  echo "Error: no secrets found for env '$ENV_NAME' (checked $ENCRYPTED_DIR and $PLAINTEXT_DIR)." >&2
  exit 1
fi

echo "kubectl context: $(kubectl config current-context 2>/dev/null || echo '?')"
# Secrets land in namespaces that later steps (observability, minecraft, wireguard...)
# create; on a fresh cluster those do not exist yet, and kubectl apply would fail on
# them. Create any missing namespace up front -- Helm and ArgoCD adopt existing ones.
if [[ -d "$apply_target" ]]; then ns_files=("$apply_target"/*.y*ml); else ns_files=("$apply_target"); fi
for ns in $(for f in "${ns_files[@]}"; do
              yq -r 'select(.kind == "Secret") | .metadata.namespace // "default"' "$f" 2>/dev/null; done | sort -u); do
  if ! kubectl get namespace "$ns" >/dev/null 2>&1; then
    if [[ -n "$DRY_RUN" ]]; then echo "would create namespace $ns"; else
      kubectl create namespace "$ns" && echo "created namespace $ns"; fi
  fi
done
# The shared directory mixes Kubernetes manifests with flat credential files that the
# provisioning scripts parse themselves (cloudflare.yaml, *.txt). kubectl rejects those
# ("apiVersion not set"), so in directory mode apply only files that declare a kind.
if [[ -d "$apply_target" ]]; then
  manifest_dir="$(private_dir)" || exit 1
  skipped=()
  for f in "$apply_target"/*.y*ml; do
    [[ -f "$f" ]] || continue
    if yq -e '.kind' "$f" >/dev/null 2>&1; then
      cp "$f" "$manifest_dir/" || { echo "Error: could not copy $(basename "$f"); nothing was applied." >&2; exit 1; }
    else
      skipped+=("$(basename "$f")")
    fi
  done
  (( ${#skipped[@]} )) && echo "Skipping non-manifest file(s) (no 'kind:'; read directly by the scripts): ${skipped[*]}"
  apply_target="$manifest_dir"
fi
if [[ -d "$apply_target" ]]; then manifests=("$apply_target"/*.y*ml); else manifests=("$apply_target"); fi
apply_secrets || exit 1
if [[ -n "$DRY_RUN" ]]; then echo "Dry run: nothing was applied. Checked: $apply_target"; else echo "Secrets applied from: $apply_target"; fi
