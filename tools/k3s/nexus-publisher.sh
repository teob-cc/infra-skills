#!/usr/bin/env bash
set -euo pipefail
# Admin credentials and the new password pass through variables, argv of jq and printf on every path: no
# xtrace, whatever the caller asked for (bash -x, SHELLOPTS).
{ set +x; } 2>/dev/null

# A Nexus user that may publish only under given paths, for another org's CI (INFRA-268): for example the
# teob-cc libraries (Maven group cc.teob, npm scope @teob) published from teob-cc's GitHub Actions to this
# environment's Nexus, without the right to touch anything else in the same repositories.
#
#   - a content selector  <user>-paths   path =^ "/cc/teob/" or path =^ "/@teob/" (one clause per --path)
#   - per repository a privilege  <user>-<repo>  (repository-content-selector: browse, read, add, edit; no delete)
#   - a role  <user>  holding those privileges
#   - the user  <user>  with that role only
#   - secrets.plain/nexus-publisher-<user>.secret.yaml  the password (Secret in the Nexus namespace; encrypt with
#     tools/sops/encrypt.sh). A rerun keeps the password; --rotate-password makes a new one.
#   - with --github <owner/repo>: the repository's GitHub environment (default `nexus`) gets the secrets
#     NEXUS_USERNAME and NEXUS_PASSWORD and the variable NEXUS_REGISTRY (nexus-api.<HOSTNAME>), through the
#     operator's gh login. Workflows then name the environment and need no hostname of their own.
#
# Nothing is printed of the password or the admin credentials. Idempotent.
#
# Usage:
#   tools/k3s/nexus-publisher.sh <env> <user> --path <prefix> [--path <prefix>...] [--repo <repo>...]
#       [--github <owner/repo>...] [--github-env <name>] [--rotate-password] [--dry-run]
#
#   --path       a path prefix the user may write, e.g. cc/teob (Maven group cc.teob) or @teob (npm scope)
#   --repo       repositories to grant (default: maven-releases maven-snapshots npm-private, those that exist)
#   --dry-run    read Nexus and GitHub, print every change, make none
#
# Admin credentials: Secret nexus-admin-credentials in NAMESPACE_NEXUS (default nexus), as nexus.sh keeps it.
# API: https://${NEXUS_API_HOST:-nexus-api.<HOSTNAME>}/service/rest.

REPO_ROOT="$(cd "$(dirname "$0")"/../.. && pwd)"
# shellcheck disable=SC1091
source "$REPO_ROOT/tools/provision-common.sh"
ENVS_ROOT=$(provision::envs_root)

usage() { sed -n '/^# Usage:/,/^# Admin/p' "$0" | sed 's/^# \{0,1\}//' >&2; exit 1; }
[[ $# -ge 2 ]] || usage
provision::load_env "$1" || { echo "ERROR: Environment '$1' not found" >&2; exit 1; }
USER_ID=$2; shift 2

PATHS=() REPOS=() GH_REPOS=() GH_ENV=nexus ROTATE=false DRY_RUN=false
while [[ $# -gt 0 ]]; do
  case "$1" in
    --path) PATHS+=("${2:?--path needs a value}"); shift 2 ;;
    --repo) REPOS+=("${2:?--repo needs a value}"); shift 2 ;;
    --github) GH_REPOS+=("${2:?--github needs owner/repo}"); shift 2 ;;
    --github-env) GH_ENV=${2:?--github-env needs a name}; shift 2 ;;
    --rotate-password) ROTATE=true; shift ;;
    --dry-run) DRY_RUN=true; shift ;;
    *) echo "Unknown option: $1" >&2; usage ;;
  esac
done

log() { echo "[nexus-publisher] $*"; }
info() { echo "[nexus-publisher:info] $*"; }
err() { echo "[nexus-publisher:error] $*" >&2; }

[[ "$USER_ID" =~ ^[a-z][a-z0-9-]{1,40}$ ]] || { err "user '$USER_ID': lowercase letters, digits and dashes"; exit 1; }
[[ "$USER_ID" != admin && "$USER_ID" != anonymous ]] || { err "'$USER_ID' is a built-in user"; exit 1; }
(( ${#PATHS[@]} > 0 )) || { err "at least one --path"; exit 1; }
for p in "${PATHS[@]}"; do
  [[ "$p" =~ ^@?[A-Za-z0-9][A-Za-z0-9._/-]*$ && "$p" != *..* ]] || { err "path '$p': a plain prefix like cc/teob or @teob"; exit 1; }
done
for r in ${GH_REPOS[@]+"${GH_REPOS[@]}"}; do [[ "$r" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]] || { err "--github '$r': owner/repo"; exit 1; }; done

provision::validate_kubectl_context || exit 1
for t in jq yq curl openssl; do command -v "$t" >/dev/null || { err "needs $t"; exit 1; }; done
(( ${#GH_REPOS[@]} == 0 )) || command -v gh >/dev/null || { err "--github needs the gh CLI, logged in"; exit 1; }

NAMESPACE_NEXUS="${NAMESPACE_NEXUS:-nexus}"
NEXUS_API_HOST="${NEXUS_API_HOST:-nexus-api.${HOSTNAME}}"
API="https://${NEXUS_API_HOST}/service/rest"

ADMIN_USER=$(kubectl -n "$NAMESPACE_NEXUS" get secret nexus-admin-credentials -o jsonpath='{.data.username}' 2>/dev/null | base64 -d 2>/dev/null || true)
ADMIN_PASS=$(kubectl -n "$NAMESPACE_NEXUS" get secret nexus-admin-credentials -o jsonpath='{.data.password}' 2>/dev/null | base64 -d 2>/dev/null || true)
[[ -n "$ADMIN_USER" && -n "$ADMIN_PASS" ]] || { err "no Secret ${NAMESPACE_NEXUS}/nexus-admin-credentials"; exit 1; }

# nx METHOD PATH [BODY [CONTENT-TYPE]] -> body, newline, HTTP code. Credentials go through -K, never argv.
nx() {
  local args=(-sS --max-time 30 -X "$1" -H 'Accept: application/json' -w '\n%{http_code}')
  [[ -n "${3:-}" ]] && args+=(-H "Content-Type: ${4:-application/json}" --data-binary @-)
  # printf, not a here-string: a here-string appends a newline, which a text/plain password would keep
  curl "${args[@]}" -K <(provision::curl_user_cfg "$ADMIN_USER" "$ADMIN_PASS") "${API}$2" \
    < <(printf '%s' "${3:-}") 2>/dev/null || printf '\n000'
}
body() { printf '%s' "${1%$'\n'*}"; }
code() { printf '%s' "${1##*$'\n'}"; }
# write METHOD PATH BODY WHAT [secret [CONTENT-TYPE]]: a change; printed instead in a dry run. `secret`: the body
# holds the password, so neither it nor Nexus's answer, which can repeat it, is printed.
write() {
  local method=$1 path=$2 data=$3 what=$4 out shown=$3
  [[ "${5:-}" == secret ]] && shown='<password>'
  if [[ "$DRY_RUN" == true ]]; then
    log "(dry run) $method $path $shown"
    return 0
  fi
  out=$(nx "$method" "$path" "$data" "${6:-application/json}")
  case "$(code "$out")" in
    200|201|204) info "✓ $what" ;;
    *) if [[ "${5:-}" == secret ]]; then
         err "$what: HTTP $(code "$out") (000 = no answer; what Nexus says is not shown, it can repeat the password)"
         [[ "$new_password" != true ]] ||
           err "  The new password is in no file. If Nexus took it all the same, run again with --rotate-password"
       else err "$what: HTTP $(code "$out") $(body "$out" | provision::redacted_answer | head -c 300)"; fi
       exit 1 ;;
  esac
}

log "Nexus publisher '${USER_ID}' on ${ENV_NAME} (${NEXUS_API_HOST})$([[ "$DRY_RUN" == true ]] && echo ' (dry run)')"
out=$(nx GET /v1/status/writable)
[[ "$(code "$out")" == 200 ]] || { err "Nexus at ${API} not writable or not reachable (HTTP $(code "$out"))"; exit 1; }
out=$(nx GET /v1/repositories)
[[ "$(code "$out")" == 200 ]] || { err "cannot list repositories (HTTP $(code "$out")): wrong admin credentials?"; exit 1; }
REPO_JSON=$(body "$out")

# --- repositories: given, else the defaults that exist; hosted only (a proxy or group takes no uploads) ---
explicit=true
if (( ${#REPOS[@]} == 0 )); then explicit=false; REPOS=(maven-releases maven-snapshots npm-private); fi
GRANTS=() # repo:format
for r in "${REPOS[@]}"; do
  row=$(jq -c --arg n "$r" '.[] | select(.name == $n)' <<<"$REPO_JSON")
  if [[ -z "$row" ]]; then
    [[ "$explicit" == true ]] && { err "repository '$r' does not exist"; exit 1; }
    info "skipping ${r}: not in this Nexus"; continue
  fi
  [[ "$(jq -r .type <<<"$row")" == hosted ]] || { err "repository '$r' is $(jq -r .type <<<"$row"), not hosted"; exit 1; }
  GRANTS+=("${r}:$(jq -r .format <<<"$row")")
done
(( ${#GRANTS[@]} > 0 )) || { err "no repository to grant"; exit 1; }

# --- password: the working copy in secrets.plain unless --rotate-password; before anything is changed ---
SECRETS_DIR="$ENVS_ROOT/${ENV_NAME}/secrets.plain"
SECRET_FILE="${SECRETS_DIR}/nexus-publisher-${USER_ID}.secret.yaml"
PASSWORD=""
if [[ "$ROTATE" != true && -f "$SECRET_FILE" ]]; then
  # The dot keeps the line breaks at the end, which $(...) drops: one is yq's own.
  PASSWORD=$(yq -r 'select(di == 0) | .stringData.password // ""' "$SECRET_FILE" 2>/dev/null && echo .) || {
    err "cannot read the password in ${SECRET_FILE} (not valid YAML?)"; exit 1; }
  PASSWORD=${PASSWORD%.}; PASSWORD=${PASSWORD%$'\n'}
  [[ "$PASSWORD" != *[$'\r\n']* ]] || { err "the password in ${SECRET_FILE} has a line break; take it out, or pass --rotate-password"; exit 1; }
fi
new_password=false
if [[ -z "$PASSWORD" ]]; then
  provision::random_without '+/=' PASSWORD 30 30+ || exit 1
  new_password=true
fi

# --- content selector ---
EXPR=$(printf '%s\n' "${PATHS[@]}" | jq -Rrs 'split("\n") | map(select(length > 0) | "path =^ \"/\(.)/\"") | join(" or ")')
SELECTOR="${USER_ID}-paths"
SEL_BODY=$(jq -nc --arg n "$SELECTOR" --arg e "$EXPR" --arg d "Paths ${USER_ID} may publish (nexus-publisher.sh)" \
  '{name: $n, description: $d, expression: $e}')
out=$(nx GET "/v1/security/content-selectors/${SELECTOR}")
case "$(code "$out")" in
  200) if [[ "$(body "$out" | jq -r .expression)" == "$EXPR" ]]; then info "content selector ${SELECTOR}: up to date ($EXPR)"
       else write PUT "/v1/security/content-selectors/${SELECTOR}" "$SEL_BODY" "content selector ${SELECTOR}: $EXPR"; fi ;;
  404) write POST /v1/security/content-selectors "$SEL_BODY" "content selector ${SELECTOR}: $EXPR" ;;
  *) err "content selector ${SELECTOR}: HTTP $(code "$out")"; exit 1 ;;
esac

# --- privileges, one per repository ---
PRIVS=()
for g in "${GRANTS[@]}"; do
  repo=${g%%:*} fmt=${g#*:} priv="${USER_ID}-${g%%:*}"
  PRIVS+=("$priv")
  pb=$(jq -nc --arg n "$priv" --arg r "$repo" --arg f "$fmt" --arg s "$SELECTOR" \
    '{name: $n, description: "Publish to \($r) under the selector \($s)", actions: ["BROWSE","READ","ADD","EDIT"],
      format: $f, repository: $r, contentSelector: $s}')
  out=$(nx GET "/v1/security/privileges/${priv}")
  case "$(code "$out")" in
    200) if [[ "$(body "$out" | jq -c '{r: .repository, f: .format, s: .contentSelector, a: (.actions | sort)}')" == \
               "$(jq -c '{r: .repository, f: .format, s: .contentSelector, a: (.actions | sort)}' <<<"$pb")" ]]; then
           info "privilege ${priv}: up to date"
         else write PUT "/v1/security/privileges/repository-content-selector/${priv}" "$pb" "privilege ${priv}"; fi ;;
    404) write POST /v1/security/privileges/repository-content-selector "$pb" "privilege ${priv} (${repo}, ${fmt})" ;;
    *) err "privilege ${priv}: HTTP $(code "$out")"; exit 1 ;;
  esac
done

# --- role ---
ROLE_BODY=$(printf '%s\n' "${PRIVS[@]}" | jq -Rsc --arg id "$USER_ID" \
  '{id: $id, name: $id, description: "Publish under its content selector (nexus-publisher.sh)",
    privileges: (split("\n") | map(select(length > 0)) | sort), roles: []}')
out=$(nx GET "/v1/security/roles/${USER_ID}")
case "$(code "$out")" in
  200) if [[ "$(body "$out" | jq -c '{p: (.privileges | sort), r: .roles}')" == "$(jq -c '{p: .privileges, r: .roles}' <<<"$ROLE_BODY")" ]]; then
         info "role ${USER_ID}: up to date"
       else write PUT "/v1/security/roles/${USER_ID}" "$ROLE_BODY" "role ${USER_ID}"; fi ;;
  404) write POST /v1/security/roles "$ROLE_BODY" "role ${USER_ID}" ;;
  *) err "role ${USER_ID}: HTTP $(code "$out")"; exit 1 ;;
esac

# --- user ---
out=$(nx GET "/v1/security/users?userId=${USER_ID}")
[[ "$(code "$out")" == 200 ]] || { err "users: HTTP $(code "$out")"; exit 1; }
existing=$(body "$out" | jq -c --arg u "$USER_ID" '[.[] | select(.userId == $u)][0] // empty')
if [[ -z "$existing" ]]; then
  # The password goes to jq on stdin, not as an argument.
  ub=$(printf '%s' "$PASSWORD" | jq -Rsc --arg u "$USER_ID" \
    '{userId: $u, firstName: $u, lastName: "publisher", emailAddress: "\($u)@nexus.invalid", password: .,
      status: "active", roles: [$u]}')
  write POST /v1/security/users "$ub" "user ${USER_ID} (role ${USER_ID} only)" secret
else
  [[ "$(jq -r .source <<<"$existing")" == default ]] || { err "user ${USER_ID} exists in realm $(jq -r .source <<<"$existing"), not a local user"; exit 1; }
  if [[ "$(jq -c '.roles' <<<"$existing")" != "[\"${USER_ID}\"]" ]]; then
    write PUT "/v1/security/users/${USER_ID}" "$(jq -c --arg u "$USER_ID" '.roles = [$u] | .status = "active"' <<<"$existing")" \
      "user ${USER_ID}: roles set to [${USER_ID}] (were $(jq -c .roles <<<"$existing"))"
  else
    info "user ${USER_ID}: exists, role ${USER_ID} only"
  fi
  if [[ "$new_password" == true && "$ROTATE" != true ]]; then
    err "user ${USER_ID} exists but ${SECRET_FILE} has no password: decrypt the sops copy"
    err "  (tools/sops/decrypt.sh ${ENV_NAME}) or pass --rotate-password, then update every consumer (--github)"
    exit 1
  fi
  if [[ "$new_password" == true ]]; then
    write PUT "/v1/security/users/${USER_ID}/change-password" "$PASSWORD" "user ${USER_ID}: new password" secret text/plain
  fi
fi

if [[ "$DRY_RUN" == true ]]; then
  log "(dry run) write ${SECRET_FILE}"
else
  password_yaml=$(provision::yaml_value PASSWORD) || { err "could not write the password to ${SECRET_FILE}"; exit 1; }
  mkdir -p "$SECRETS_DIR"
  ( umask 077
    cat >"$SECRET_FILE" <<YAML
apiVersion: v1
kind: Secret
metadata:
  name: nexus-publisher-${USER_ID}
  namespace: ${NAMESPACE_NEXUS}
type: Opaque
stringData:
  # Nexus user ${USER_ID}: publishes to $(printf '%s ' "${GRANTS[@]%%:*}")under ${EXPR} (tools/k3s/nexus-publisher.sh)
  registry: ${NEXUS_API_HOST}
  username: "${USER_ID}"
  password: ${password_yaml}
YAML
  ) || { err "could not write ${SECRET_FILE}: run again with --rotate-password when that is repaired"; exit 1; }
  info "✓ ${SECRET_FILE} (encrypt: tools/sops/encrypt.sh ${ENV_NAME} $(basename "$SECRET_FILE"))"
fi

# --- check: Nexus takes the login, and refuses it outside its paths; before GitHub gets the password ---
if [[ "$DRY_RUN" != true ]]; then
  first=${GRANTS[0]%%:*}
  probe="org/example/nexus-publisher-probe/0/nexus-publisher-probe-0.pom"
  c=$(curl -s -o /dev/null -w '%{http_code}' --max-time 20 -X PUT --data-binary @- \
    -K <(provision::curl_user_cfg "$USER_ID" "$PASSWORD") "https://${NEXUS_API_HOST}/repository/${first}/${probe}" \
    < <(printf '<project/>') || echo 000)
  unsent=""
  (( ${#GH_REPOS[@]} == 0 )) || unsent=". GitHub was not changed; re-run when this is repaired"
  case "$c" in
    403) info "✓ refused outside its paths (PUT ${first}/${probe}: 403)" ;;
    401) err "Nexus does not accept the user with this password (401): correct it in ${SECRET_FILE}, or pass --rotate-password${unsent}"; exit 1 ;;
    *) err "a PUT outside the paths returned HTTP ${c}, expected 403: check the selector, and delete ${first}/${probe} if it landed${unsent}"; exit 1 ;;
  esac
fi

# --- GitHub environments ---
for r in ${GH_REPOS[@]+"${GH_REPOS[@]}"}; do
  if [[ "$DRY_RUN" == true ]]; then
    log "(dry run) ${r}: environment ${GH_ENV}; secrets NEXUS_USERNAME, NEXUS_PASSWORD; variable NEXUS_REGISTRY=${NEXUS_API_HOST}"
    continue
  fi
  gh api -X PUT "repos/${r}/environments/${GH_ENV}" --silent || { err "${r}: cannot create environment ${GH_ENV}"; exit 1; }
  printf '%s' "$USER_ID" | gh secret set NEXUS_USERNAME --env "$GH_ENV" -R "$r" >/dev/null
  printf '%s' "$PASSWORD" | gh secret set NEXUS_PASSWORD --env "$GH_ENV" -R "$r" >/dev/null
  gh variable set NEXUS_REGISTRY --env "$GH_ENV" -R "$r" --body "$NEXUS_API_HOST" >/dev/null
  info "✓ ${r}: environment ${GH_ENV} has NEXUS_USERNAME, NEXUS_PASSWORD, NEXUS_REGISTRY"
done
log "done"
