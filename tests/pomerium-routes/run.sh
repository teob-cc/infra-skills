#!/usr/bin/env bash
# Checks the Pomerium route helpers of tools/provision-common.sh (provision::pomerium_routes_add,
# provision::pomerium_routes_add_for_groups, provision::_pomerium_routes_upsert,
# provision::pomerium_routes_remove) and ensure_grafana_pomerium of tools/k3s/observability.sh
# (INFRA-253) without a cluster: kubectl is a stand-in (stubs/) that logs every call, the
# environment is a temp envs/fake with a routes file copied from fixtures/.
#
# What it checks:
#   1. a new route is what origin/main 2c39306 wrote, byte for byte, for every caller's shape
#      (argocd/nexus/kafka/scylla/mysql, wireguard's defaults, pgweb/amneziawg groups, Grafana
#      with and without GRAFANA_FRAME_ANCESTORS), and Pomerium is reloaded;
#   2. an existing route keeps its access fields (policy) and every key the caller does not set
#      (timeout, other response headers), its place in the file and the comments: Grafana's
#      route, and argocd's route through pomerium_routes_add;
#   3. GRAFANA_ALLOWED_GROUPS: rendered as one claim/groups per entry (blanks trimmed), written
#      over an existing allow_any_authenticated_user; the same groups as the file's policy change
#      nothing; provision::pomerium_groups_valid accepts and refuses the right values, and
#      observability.sh checks the property before any cluster call;
#   4. path routes on the same host (Grafana's /mcp prefix route) and other hosts' routes are
#      untouched in every case; a stale duplicate catch-all is dropped;
#   5. a run that leaves the file as it was writes nothing (bytes and mode) and makes no reload
#      call (no read or write of the live routes, no rollout restart; only the annotation for an
#      owed restart is read, see V3); the same for pomerium_routes_remove of a host without a route;
#      a second identical run is a no-op;
#   6. GRAFANA_FRAME_ANCESTORS set then unset: the CSP header comes and goes, other response
#      headers stay;
#   7. pomerium_routes_add_for_groups (pgweb, amneziawg) still replaces the access of an existing
#      route (a changed PGWEB_ALLOWED_GROUPS lands) and now keeps its other keys.
#   R1. a refused Secret apply, a refused rollout or an unreadable Secret: the caller fails
#       (ensure_grafana_pomerium, pomerium_routes_add, pomerium_routes_remove), the routes file
#       stays as it was, and the identical rerun applies and restarts (the live routes are then
#       the file's); an unreadable Secret is never overwritten;
#   R2. a failed or silently short write of the routes file (a stand-in cat) leaves the file as it
#       was (bytes, mode, no temp file), the caller fails, the rerun writes it; the file is
#       replaced by a rename;
#   R3. GRAFANA_ALLOWED_GROUPS with glob characters is refused even when the cwd has matching
#       files, and the validator checks the entries the renderer makes;
#   R4. a CSP change keeps the head and inline comments of the sibling header; set then unset
#       gives the fixture back byte for byte.
#   R5. a Forbidden `get deploy` fails the reload (file kept, retried by the identical rerun); a
#       real NotFound still succeeds with a warning;
#   R6. a refused Ingress apply fails ensure_grafana_pomerium before any route call, also under
#       set -e at the `|| exit 1` call site;
#   R7. a relative symlink (and a chain of two) stays a link and its referent is replaced (mode
#       kept, no temp files, rerun a no-op); a symlink loop is refused before any reload.
#   S1-S8. header secrets (INFRA-263), DUMMY values and stubs/sops: ${secret:<file>:<key>} is
#       resolved into the live config (stringData, data, embedded) while the routes file keeps the
#       reference; unchanged content writes nothing and reloads nothing; a missing key, empty or
#       multi-line value, missing file, failed decrypt, malformed reference or one outside a header
#       value aborts before any Pomerium Secret or restart call; no value on stdout/stderr (also under set -x and in a
#       Helm error that quotes the values), on a command line, or in a leftover temp copy;
#       apply-pomerium-routes.sh hands Helm the resolved values.
#   T1-T8. the review of 8e4d80e (INFRA-263 comment 17584): the previous live config, plain, base64
#       or escaped, is not traced (T1); Helm's output is withheld in apply-pomerium-routes.sh and in
#       provision_pomerium of identity.sh, with and without a routes file (T2); references are found
#       in the decoded scalars and an unreadable file is an error (T3); TERM and KILL while Helm,
#       sops or kubectl waits leave no value on disk and the caller's traps still run (T4); equal
#       resolved content is a no-op, a rotated secret and a failed restart are not (T5); a link out
#       of secrets.sops is refused (T6); a literal header next to references is not traced and not
#       in an argument or the environment of jq/yq (T7); provision_pomerium itself (T8).
#   U1-U7. the review of dd77dc7 (INFRA-263 comment 21762): one resolution per run (U1); a rollout
#       that does not finish leaves the restart owed (U2); "unchanged" compares the complete live
#       config, the exact image and the state of the rollout (U3); a read that fails stops the run,
#       with no error text that quotes a value, and is never an empty answer (U4); routes of the
#       release with an unresolved reference are refused, and Helm runs once (U5); after INT, TERM or
#       HUP nothing more is applied and the caller's trap runs (U6); an inherited allexport (U7).
#   V1-V7. the review of a7107fd: YAML that yq and Helm read differently is refused next to references
#       (a merge key, an unquoted yes or 010) and works as before without them (V1); a comparison that
#       fails stops the run, and "nothing there yet" is a difference (V2); a helper that changes
#       nothing does a restart that is still owed (V3); a Secret that Helm creates is owed a restart
#       from the start (V4); a caller's trap that returns, and a signal in the first step (V5);
#       messages say what is known (V6); the note after the upgrade, for a chart without it (V7).
#
# Usage: tests/pomerium-routes/run.sh        (needs bash, jq, yq v4, git for check 1; sops is a stub)
# The helpers run in subshells on purpose (each case its own PATH, STUB_LOG and envs root), and the
# single-quoted $ are jq variables.
# shellcheck disable=SC2016,SC2030,SC2031
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
REPO="$(cd "$HERE/../.." && pwd)"
for tool in jq yq; do
  command -v "$tool" >/dev/null 2>&1 || { echo "Missing: $tool" >&2; exit 1; }
done
WORK="$(mktemp -d -t pomerium-routes-test-XXXX)"
trap 'rm -rf "$WORK"' EXIT
BASE_COMMIT=2c39306

failures=0
ok() { echo "ok    $*"; }
fail() { echo "FAIL  $*"; failures=$((failures + 1)); }
check() { # <description> <command...>
  local what="$1"; shift
  if "$@"; then ok "$what"; else fail "$what"; fi
}

G=https://grafana.fake.example.test
GTO=http://grafana.observability.svc.cluster.local:80

# setup <case> <fixture file|none>: a fresh envs/fake for one case
setup() {
  local dir="$WORK/$1"
  mkdir -p "$dir/envs/fake"
  [[ "$2" == none ]] || cp "$HERE/fixtures/$2" "$dir/envs/fake/pomerium-routes.yaml"
  : > "$dir/kubectl.log"
}
routes_file() { echo "$WORK/$1/envs/fake/pomerium-routes.yaml"; }

# run_common <case> <common.sh> <function> <args...>: one helper call against the stand-ins; its
# exit status is the helper's (callers that expect a failure take it with || rc=$?). PRELUDE, when
# set, is evaluated after sourcing (case-local stand-in functions).
run_common() {
  local dir="$WORK/$1" common="$2"; shift 2
  ( export PATH="$HERE/stubs:$PATH" STUB_LOG="$dir/kubectl.log" INFRA_ENVS_ROOT="$dir/envs" ENV_NAME=fake
    # shellcheck disable=SC1090
    source "$common"
    eval "${PRELUDE:-}"   # a stand-in function for one case (e.g. a failing cat)
    "$@" ) >>"$dir/output.txt" 2>&1
}
run_new() { local c="$1"; shift; run_common "$c" "$REPO/tools/provision-common.sh" "$@"; }

# grafana <case> <GRAFANA_ALLOWED_GROUPS> <grafana_frame_csp>: ensure_grafana_pomerium as
# observability.sh defines it, with the variables the script would have set
GRAFANA_FN="$WORK/ensure_grafana_pomerium.sh"
sed -n '/^ensure_grafana_pomerium() {$/,/^}$/p' "$REPO/tools/k3s/observability.sh" > "$GRAFANA_FN"
[[ -s "$GRAFANA_FN" ]] || { echo "ensure_grafana_pomerium not found in observability.sh" >&2; exit 1; }
grafana() {
  local dir="$WORK/$1"
  # The variables and log helpers are read by the sourced ensure_grafana_pomerium.
  # shellcheck disable=SC2034,SC2329
  ( export PATH="$HERE/stubs:$PATH" STUB_LOG="$dir/kubectl.log" INFRA_ENVS_ROOT="$dir/envs" ENV_NAME=fake
    # shellcheck disable=SC1091
    source "$REPO/tools/provision-common.sh"
    log() { echo "[observability] $*"; }
    info() { echo "[observability:info] $*"; }
    warn() { echo "[observability:warn] $*" >&2; }
    err() { echo "[observability:error] $*" >&2; }
    eval "${PRELUDE:-}"
    GRAFANA_HOST=grafana.fake.example.test NAMESPACE_SSO=sso NAMESPACE_OBSERVABILITY=observability
    CLUSTER_ISSUER=letsencrypt INGRESS_CLASS=traefik
    GRAFANA_ALLOWED_GROUPS="$2" grafana_frame_csp="$3"
    # shellcheck disable=SC1090
    source "$GRAFANA_FN"
    ensure_grafana_pomerium ) >>"$dir/output.txt" 2>&1
}

# catch_all <case> <from>: the first catch-all route of <from>, as compact JSON ("null" if none)
catch_all() {
  yq -o=json -I=0 '.config.routes // []' "$(routes_file "$1")" |
    jq -c --arg f "$2" '[.[] | select(.from == $f and (has("prefix") or has("path") or has("regex") | not))][0]'
}
# others <case|file>: every route except Grafana's catch-all routes, in order
others_of() {
  yq -o=json -I=0 '.config.routes // []' "$1" |
    jq -c --arg f "$G" '[.[] | select(.from != $f or has("prefix") or has("path") or has("regex"))]'
}
reloaded() { grep -q "rollout restart" "$WORK/$1/kubectl.log"; }
# Without a change the one call allowed is the read of the annotation that says a restart is owed.
OWED_READ='-n [a-z]+ get secret pomerium-config --ignore-not-found -o jsonpath=\{\.metadata\.annotations\.infra-skills/restart-pending\}'
no_reload_calls() { ! grep -qE "pomerium-config|rollout|create secret" <<<"$(grep -vxE -- "$OWED_READ" "$WORK/$1/kubectl.log")"; }
jqe() { jq -e "$@" >/dev/null; }   # jq -e, quiet: for check
json_eq() { [[ "$(jq -cS . <<<"$1")" == "$(jq -cS . <<<"$2")" ]]; }

# --- 1. new routes: as origin/main made them -------------------------------------------------
OLD_COMMON="$WORK/provision-common.${BASE_COMMIT}.sh"
if git -C "$REPO" show "${BASE_COMMIT}:tools/provision-common.sh" > "$OLD_COMMON" 2>/dev/null; then
  csp="frame-ancestors 'self' https://portal.example.test"
  csp_extra=$(jq -cn --arg c "$csp" '{set_response_headers: {"Content-Security-Policy": $c}}')
  # <name> <old call...> -- <new call...>; "grafana" as the new call runs ensure_grafana_pomerium
  fresh_same() {
    local name="$1"; shift
    local old=() new=()
    while [[ "$1" != "--" ]]; do old+=("$1"); shift; done
    shift; new=("$@")
    for fx in none empty; do
      setup "fresh-$name-$fx-old" none; setup "fresh-$name-$fx-new" none
      if [[ "$fx" == empty ]]; then
        printf 'config:\n  routes: []\n' > "$(routes_file "fresh-$name-$fx-old")"
        printf 'config:\n  routes: []\n' > "$(routes_file "fresh-$name-$fx-new")"
      fi
      run_common "fresh-$name-$fx-old" "$OLD_COMMON" "${old[@]}"
      if [[ "${new[0]}" == grafana ]]; then
        grafana "fresh-$name-$fx-new" "${new[1]}" "${new[2]}"
      else
        run_new "fresh-$name-$fx-new" "${new[@]}"
      fi
      check "new route ($name, routes file $fx) is byte for byte what ${BASE_COMMIT} wrote" \
        cmp -s "$(routes_file "fresh-$name-$fx-old")" "$(routes_file "fresh-$name-$fx-new")"
      check "new route ($name, routes file $fx) reloads Pomerium" reloaded "fresh-$name-$fx-new"
    done
  }
  fresh_same argocd provision::pomerium_routes_add https://argocd.fake.example.test http://argocd-server.argocd.svc.cluster.local:80 sso true true true \
    -- provision::pomerium_routes_add https://argocd.fake.example.test http://argocd-server.argocd.svc.cluster.local:80 sso true true true
  fresh_same wireguard provision::pomerium_routes_add https://wg.fake.example.test http://wireguard-wg-portal.wireguard.svc.cluster.local:8888 sso \
    -- provision::pomerium_routes_add https://wg.fake.example.test http://wireguard-wg-portal.wireguard.svc.cluster.local:8888 sso
  fresh_same pgweb provision::pomerium_routes_add_for_groups https://pgweb.fake.example.test http://pgweb.postgres.svc.cluster.local:8081 "fake-org:admins, fake-org:dba" sso \
    -- provision::pomerium_routes_add_for_groups https://pgweb.fake.example.test http://pgweb.postgres.svc.cluster.local:8081 "fake-org:admins, fake-org:dba" sso
  fresh_same grafana provision::pomerium_routes_add "$G" "$GTO" sso true true true '{}' -- grafana "" ""
  fresh_same grafana-csp provision::pomerium_routes_add "$G" "$GTO" sso true true true "$csp_extra" -- grafana "" "$csp"
else
  fail "cannot read tools/provision-common.sh at ${BASE_COMMIT} (needs the git history)"
fi

# Grafana with groups on a new route: the policy, no allow_any
setup fresh-grafana-groups none
grafana fresh-grafana-groups "fake-org:uce, fake-org:admins" ""
check "new Grafana route with GRAFANA_ALLOWED_GROUPS: policy on both groups, no allow_any" \
  json_eq "$(catch_all fresh-grafana-groups "$G")" \
  "{\"from\":\"$G\",\"to\":\"$GTO\",\"preserve_host_header\":true,\"pass_identity_headers\":true,
    \"policy\":[{\"allow\":{\"or\":[{\"claim/groups\":\"fake-org:uce\"},{\"claim/groups\":\"fake-org:admins\"}]}}]}"

# --- 2./4./5. the prod-like file: Grafana without groups changes nothing -----------------------
setup prod-keep prod-like.yaml
before="$WORK/prod-keep/before.yaml"
cp "$(routes_file prod-keep)" "$before"
chmod 644 "$(routes_file prod-keep)"
grafana prod-keep "" ""
check "Grafana run on a route with a policy: the file is byte for byte unchanged" cmp -s "$before" "$(routes_file prod-keep)"
check "Grafana run on a route with a policy: no reload call (no read or write of the live routes, no rollout)" no_reload_calls prod-keep
check "Grafana run on a route with a policy: looks once whether a restart is owed" \
  [ "$(grep -cxE -- "$OWED_READ" "$WORK/prod-keep/kubectl.log")" = 1 ]
check "Grafana run on a route with a policy: says the route is unchanged" grep -q "unchanged" "$WORK/prod-keep/output.txt"

# the same with a 'to' that differs (no :80): only 'to' changes, the rest stays, Pomerium reloads
setup prod-to prod-like.yaml
sed -i.bak 's#to: "http://grafana.observability.svc.cluster.local:80"#to: http://grafana.observability.svc.cluster.local#' "$(routes_file prod-to)"
rm -f "$(routes_file prod-to).bak"
chmod 644 "$(routes_file prod-to)"
before_json=$(catch_all prod-to "$G")
before_others=$(others_of "$(routes_file prod-to)")
grafana prod-to "" ""
after_json=$(catch_all prod-to "$G")
check "existing policy preserved (Grafana, groups unset)" \
  json_eq "$(jq -c .policy <<<"$after_json")" "$(jq -c .policy <<<"$before_json")"
check "existing route gets no allow_any_authenticated_user" \
  jqe 'has("allow_any_authenticated_user") | not' <<<"$after_json"
check "keys the caller does not set stay (timeout, X-Robots-Tag)" \
  jqe '.timeout == "60s" and .set_response_headers == {"X-Robots-Tag": "noindex"}' <<<"$after_json"
check "only 'to' changed" json_eq "$(jq -c --arg t "$GTO" '.to = $t' <<<"$before_json")" "$after_json"
check "/mcp prefix route and other hosts' routes untouched, in order" \
  json_eq "$before_others" "$(others_of "$(routes_file prod-to)")"
check "Grafana's catch-all stays after its /mcp route" \
  jqe --arg f "$G" '([to_entries[] | select(.value.from == $f and .value.prefix == "/mcp")][0].key)
                        < ([to_entries[] | select(.value.from == $f and (.value | has("prefix") | not))][0].key)' \
  <<<"$(yq -o=json -I=0 '.config.routes' "$(routes_file prod-to)")"
check "comments stay" grep -q "# Grafana UI: two teams." "$(routes_file prod-to)"
check "the 'to' change reloads Pomerium" reloaded prod-to
check "the file keeps its mode (644)" [ "$(stat -c %a "$(routes_file prod-to)" 2>/dev/null || stat -f %Lp "$(routes_file prod-to)")" = 644 ]
: > "$WORK/prod-to/kubectl.log"
cp "$(routes_file prod-to)" "$WORK/prod-to/second-before.yaml"
grafana prod-to "" ""
check "a second identical run changes nothing" \
  cmp -s "$WORK/prod-to/second-before.yaml" "$(routes_file prod-to)"
check "a second identical run: no reload call" no_reload_calls prod-to

# argocd's route (hand-written admins policy) through pomerium_routes_add: kept
setup argocd-keep prod-like.yaml
cp "$(routes_file argocd-keep)" "$WORK/argocd-keep/before.yaml"
run_new argocd-keep provision::pomerium_routes_add https://argocd.fake.example.test http://argocd-server.argocd.svc.cluster.local:80 sso true true true
check "argocd.sh-style call on a route with a policy: unchanged, no reload" \
  bash -c "cmp -s '$WORK/argocd-keep/before.yaml' '$(routes_file argocd-keep)' && ! grep -q rollout '$WORK/argocd-keep/kubectl.log'"

# --- 3. GRAFANA_ALLOWED_GROUPS ------------------------------------------------------------------
setup groups-same prod-like.yaml
cp "$(routes_file groups-same)" "$WORK/groups-same/before.yaml"
grafana groups-same "fake-org:uce,fake-org:admins" ""
check "GRAFANA_ALLOWED_GROUPS equal to the file's policy: unchanged, no reload" \
  bash -c "cmp -s '$WORK/groups-same/before.yaml' '$(routes_file groups-same)' && ! grep -q rollout '$WORK/groups-same/kubectl.log'"

setup groups-open open-grafana.yaml
before_mcp=$(others_of "$(routes_file groups-open)")
grafana groups-open " fake-org:admins , fake-org:sre " ""
after_json=$(catch_all groups-open "$G")
check "GRAFANA_ALLOWED_GROUPS rendered as a policy (blanks trimmed), allow_any removed" \
  json_eq "$after_json" "{\"from\":\"$G\",\"to\":\"$GTO\",\"preserve_host_header\":true,\"pass_identity_headers\":true,
    \"policy\":[{\"allow\":{\"or\":[{\"claim/groups\":\"fake-org:admins\"},{\"claim/groups\":\"fake-org:sre\"}]}}]}"
check "the stale duplicate catch-all is gone" \
  [ "$(yq -o=json -I=0 '.config.routes' "$(routes_file groups-open)" | jq --arg f "$G" '[.[] | select(.from == $f and (has("prefix") | not))] | length')" = 1 ]
check "/mcp prefix route untouched by the groups run" json_eq "$before_mcp" "$(others_of "$(routes_file groups-open)")"
check "the groups run reloads Pomerium" reloaded groups-open

# shellcheck disable=SC1091
valid() { ( source "$REPO/tools/provision-common.sh"; provision::pomerium_groups_valid "$1" ); }
for v in "fake-org:admins" "fake-org:admins,fake-org:uce" " fake-org:a , b2:team_x.y ," "Org-1:My-Team"; do
  check "groups valid: '$v'" valid "$v"
done
for v in "" " , " "admins" "fake-org:" ":admins" "fake org:admins" "fake-org:admins;x" "-org:admins" "o:a,b"; do
  check "groups refused: '$v'" bash -c "! ( source '$REPO/tools/provision-common.sh'; provision::pomerium_groups_valid '$v' )"
done
# observability.sh itself, with a malformed value in env.properties: it stops with the error
# after reading its kubectl context, before any other kubectl or helm call
setup obs-bad none
printf 'HOSTNAME=fake.example.test\nEXTERNAL_IP=192.0.2.10\nACME_EMAIL=ops@example.test\nGRAFANA_ALLOWED_GROUPS="fake-org:admins;x"\n' \
  > "$WORK/obs-bad/envs/fake/env.properties"
obs_rc=0
STUB_LOG="$WORK/obs-bad/kubectl.log" INFRA_ENVS_ROOT="$WORK/obs-bad/envs" KUBECONFIG=/dev/null \
  PATH="$HERE/stubs:$PATH" "$REPO/tools/k3s/observability.sh" fake >"$WORK/obs-bad/output.txt" 2>&1 || obs_rc=$?
check "observability.sh refuses a malformed GRAFANA_ALLOWED_GROUPS (exit 1, names the property)" \
  bash -c "[ $obs_rc = 1 ] && grep -q 'GRAFANA_ALLOWED_GROUPS: .* is not a comma-separated list' '$WORK/obs-bad/output.txt'"
check "... before any cluster call but the context read" \
  bash -c "! grep -v '^config current-context\$' '$WORK/obs-bad/kubectl.log' | grep -q ."

# --- 6. GRAFANA_FRAME_ANCESTORS set, then unset ---------------------------------------------------
setup csp prod-like.yaml
grafana csp "" "frame-ancestors 'self' https://portal.example.test"
check "CSP set: header on the route next to X-Robots-Tag" \
  jqe '.set_response_headers == {"X-Robots-Tag": "noindex", "Content-Security-Policy": "frame-ancestors '"'"'self'"'"' https://portal.example.test"}' \
  <<<"$(catch_all csp "$G")"
check "CSP set: policy still there" jqe '.policy | length == 1' <<<"$(catch_all csp "$G")"
grafana csp "" ""
check "CSP unset: header gone, X-Robots-Tag stays" \
  jqe '.set_response_headers == {"X-Robots-Tag": "noindex"}' <<<"$(catch_all csp "$G")"
check "CSP set then unset: route as in the fixture" \
  json_eq "$(catch_all csp "$G")" "$(yq -o=json -I=0 '.config.routes' "$HERE/fixtures/prod-like.yaml" | jq -c --arg f "$G" '[.[] | select(.from == $f and (has("prefix") | not))][0]')"
setup csp-open open-grafana.yaml
grafana csp-open "" "frame-ancestors 'self' https://portal.example.test"
grafana csp-open "" ""
check "CSP set then unset on a route without other headers: no set_response_headers left" \
  jqe 'has("set_response_headers") | not' <<<"$(catch_all csp-open "$G")"

# --- 7. pomerium_routes_add_for_groups on existing routes ----------------------------------------
setup pgweb-change prod-like.yaml
yq -i '(.config.routes[] | select(.from == "https://pgweb.fake.example.test")).timeout = "30s"' "$(routes_file pgweb-change)"
run_new pgweb-change provision::pomerium_routes_add_for_groups https://pgweb.fake.example.test http://pgweb.postgres.svc.cluster.local:8081 "fake-org:dba" sso
check "pgweb: a changed PGWEB_ALLOWED_GROUPS replaces the policy, timeout stays" \
  json_eq "$(catch_all pgweb-change https://pgweb.fake.example.test)" \
  '{"from":"https://pgweb.fake.example.test","to":"http://pgweb.postgres.svc.cluster.local:8081","preserve_host_header":true,"pass_identity_headers":true,"timeout":"30s","policy":[{"allow":{"or":[{"claim/groups":"fake-org:dba"}]}}]}'
check "pgweb change reloads Pomerium" reloaded pgweb-change
setup nexus-groups prod-like.yaml
run_new nexus-groups provision::pomerium_routes_add_for_groups https://nexus.fake.example.test http://nexus.nexus.svc.cluster.local:8081 "fake-org:admins" sso
check "for_groups over an allow_any route drops allow_any_authenticated_user" \
  jqe '(has("allow_any_authenticated_user") | not) and (.policy | length == 1)' <<<"$(catch_all nexus-groups https://nexus.fake.example.test)"

# --- 5. pomerium_routes_remove without a route ----------------------------------------------------
setup remove-none prod-like.yaml
cp "$(routes_file remove-none)" "$WORK/remove-none/before.yaml"
run_new remove-none provision::pomerium_routes_remove https://nothing.fake.example.test sso
check "remove of a host without a route: unchanged" cmp -s "$WORK/remove-none/before.yaml" "$(routes_file remove-none)"
check "remove of a host without a route: no reload call" no_reload_calls remove-none
setup remove-one prod-like.yaml
run_new remove-one provision::pomerium_routes_remove https://nexus.fake.example.test sso
check "remove of an existing route: gone, Pomerium reloaded" \
  bash -c "[ \"\$(yq '[.config.routes[] | select(.from == \"https://nexus.fake.example.test\")] | length' '$(routes_file remove-one)')\" = 0 ] && grep -q rollout '$WORK/remove-one/kubectl.log'"


# ===== Round 2 (validator findings on 5507145, INFRA-253 comment 17340) ============================
live_routes() { # <case>: the routes of the stand-in's live pomerium-config, as compact JSON
  local s="$WORK/$1/kubectl.log.secret"
  if [[ -f "$s" ]]; then yq -o=json -I=0 '.routes // []' "$s"; else echo '[]'; fi
}
file_routes() { yq -o=json -I=0 '.config.routes // []' "$(routes_file "$1")"; }
no_stray_temp() { [ -z "$(find "$WORK/$1/envs/fake" -name '.pomerium-routes.yaml.*')" ]; }

# --- R1. a failed reload fails the caller, leaves the file, and the rerun retries ----------------
# Secret apply refused: open route, GRAFANA_ALLOWED_GROUPS set
setup r1-apply open-grafana.yaml
cp "$(routes_file r1-apply)" "$WORK/r1-apply/before.yaml"
rc=0; STUB_FAIL_APPLY=1 grafana r1-apply "fake-org:admins" "" || rc=$?
check "R1 apply refused: ensure_grafana_pomerium fails (exit $rc)" [ "$rc" -ne 0 ]
check "R1 apply refused: an error, no 'route ensured'" \
  bash -c "grep -q 'Failed to ensure the Pomerium route' '$WORK/r1-apply/output.txt' && ! grep -q 'route ensured' '$WORK/r1-apply/output.txt'"
check "R1 apply refused: routes file byte for byte as before" cmp -s "$WORK/r1-apply/before.yaml" "$(routes_file r1-apply)"
check "R1 apply refused: no rollout after the failed apply" bash -c "! grep -q 'rollout restart' '$WORK/r1-apply/kubectl.log'"
check "R1 apply refused: no temp file left next to the routes file" no_stray_temp r1-apply
: > "$WORK/r1-apply/kubectl.log"
rc=0; grafana r1-apply "fake-org:admins" "" || rc=$?
check "R1 identical rerun: succeeds (exit $rc)" [ "$rc" -eq 0 ]
check "R1 identical rerun: applies the Secret and restarts Pomerium (retried)" \
  bash -c "grep -q 'applied secret pomerium-config' '$WORK/r1-apply/kubectl.log' && grep -q 'rollout restart' '$WORK/r1-apply/kubectl.log'"
check "R1 identical rerun: the file now has the groups policy, no allow_any" \
  jqe '(has("allow_any_authenticated_user") | not) and .policy == [{"allow":{"or":[{"claim/groups":"fake-org:admins"}]}}]' <<<"$(catch_all r1-apply "$G")"
check "R1 identical rerun: the live routes are the file's routes" json_eq "$(live_routes r1-apply)" "$(file_routes r1-apply)"
check "R1 live config keeps its other settings" \
  [ "$(yq '.authenticate_service_url' "$WORK/r1-apply/kubectl.log.secret")" = "https://auth.example.test" ]
: > "$WORK/r1-apply/kubectl.log"
grafana r1-apply "fake-org:admins" ""
check "R1 third run: nothing to do, no reload" no_reload_calls r1-apply

# rollout restart refused: the Secret is live, the file is not written; the rerun restarts again
setup r1-rollout open-grafana.yaml
cp "$(routes_file r1-rollout)" "$WORK/r1-rollout/before.yaml"
rc=0; STUB_FAIL_ROLLOUT=1 grafana r1-rollout "fake-org:admins" "" || rc=$?
check "R1 rollout refused: fails, file as before" bash -c "[ $rc -ne 0 ] && cmp -s '$WORK/r1-rollout/before.yaml' '$(routes_file r1-rollout)'"
: > "$WORK/r1-rollout/kubectl.log"
rc=0; grafana r1-rollout "fake-org:admins" "" || rc=$?
check "R1 rollout refused, rerun: restarts and writes the file" \
  bash -c "[ $rc -eq 0 ] && grep -q 'rollout restart' '$WORK/r1-rollout/kubectl.log' && ! cmp -s '$WORK/r1-rollout/before.yaml' '$(routes_file r1-rollout)'"

# the Secret cannot be read: no routes-only config is applied over the live one
setup r1-read open-grafana.yaml
cp "$(routes_file r1-read)" "$WORK/r1-read/before.yaml"
rc=0; STUB_FAIL_SECRET_READ=1 grafana r1-read "fake-org:admins" "" || rc=$?
check "R1 Secret read fails: fails, no Secret written, no rollout, file as before" \
  bash -c "[ $rc -ne 0 ] && ! grep -qE 'applied secret|rollout' '$WORK/r1-read/kubectl.log' && cmp -s '$WORK/r1-read/before.yaml' '$(routes_file r1-read)'"

# the other callers get the failure too (argocd.sh-style, and remove)
setup r1-argocd none
rc=0; STUB_FAIL_APPLY=1 run_new r1-argocd provision::pomerium_routes_add https://argocd.fake.example.test http://argocd-server.argocd.svc.cluster.local:80 sso true true true || rc=$?
check "R1 pomerium_routes_add returns the failure (exit $rc) and creates no routes file" \
  bash -c "[ $rc -ne 0 ] && [ ! -e '$(routes_file r1-argocd)' ]"
setup r1-remove prod-like.yaml
cp "$(routes_file r1-remove)" "$WORK/r1-remove/before.yaml"
rc=0; STUB_FAIL_APPLY=1 run_new r1-remove provision::pomerium_routes_remove https://nexus.fake.example.test sso || rc=$?
check "R1 pomerium_routes_remove returns the failure, file as before" \
  bash -c "[ $rc -ne 0 ] && cmp -s '$WORK/r1-remove/before.yaml' '$(routes_file r1-remove)'"
check "R1 observability.sh stops when ensure_grafana_pomerium fails" \
  grep -qE '^ +ensure_grafana_pomerium \|\| exit 1$' "$REPO/tools/k3s/observability.sh"

# --- R2. the routes file is replaced atomically; a failed or short write leaves it alone ---------
for variant in "fails:1" "silent:0"; do
  name=${variant%%:*} code=${variant##*:}
  setup "r2-$name" open-grafana.yaml
  chmod 640 "$(routes_file "r2-$name")"
  cp "$(routes_file "r2-$name")" "$WORK/r2-$name/before.yaml"
  # the write of the staged routes emits only "config:" (and exits $code)
  rc=0; PRELUDE="cat() { printf 'config:\n'; return $code; }" grafana "r2-$name" "fake-org:admins" "" || rc=$?
  check "R2 short write ($name, cat exit $code): ensure_grafana_pomerium fails" [ "$rc" -ne 0 ]
  check "R2 short write ($name): routes file byte for byte as before, mode 640" \
    bash -c "cmp -s '$WORK/r2-$name/before.yaml' '$(routes_file "r2-$name")' && [ \"\$(stat -c %a '$(routes_file "r2-$name")' 2>/dev/null || stat -f %Lp '$(routes_file "r2-$name")')\" = 640 ]"
  check "R2 short write ($name): says the file was not written" grep -q "was not written" "$WORK/r2-$name/output.txt"
  check "R2 short write ($name): no temp file left next to the routes file" no_stray_temp "r2-$name"
  : > "$WORK/r2-$name/kubectl.log"
  rc=0; grafana "r2-$name" "fake-org:admins" "" || rc=$?
  # the first run made the routes live and restarted Pomerium: only the file is still to be written
  check "R2 short write ($name), rerun: writes the whole file (mode 640 kept), no second restart" \
    bash -c "[ $rc -eq 0 ] && ! grep -qE 'applied secret|rollout' '$WORK/r2-$name/kubectl.log' && [ \"\$(stat -c %a '$(routes_file "r2-$name")' 2>/dev/null || stat -f %Lp '$(routes_file "r2-$name")')\" = 640 ]"
  check "R2 short write ($name), rerun: the file parses and has the policy" \
    jqe '.policy | length == 1' <<<"$(catch_all "r2-$name" "$G")"
done
setup r2-atomic open-grafana.yaml
ino_before=$(stat -c %i "$(routes_file r2-atomic)" 2>/dev/null || stat -f %i "$(routes_file r2-atomic)")
grafana r2-atomic "fake-org:admins" ""
ino_after=$(stat -c %i "$(routes_file r2-atomic)" 2>/dev/null || stat -f %i "$(routes_file r2-atomic)")
check "R2 the file is replaced by a rename (new inode), not truncated in place" [ "$ino_before" != "$ino_after" ]

# --- R3. GRAFANA_ALLOWED_GROUPS: no pathname expansion; the validated entries are the rendered ones
GLOBDIR="$WORK/r3-globdir"
mkdir -p "$GLOBDIR" && touch "$GLOBDIR/fake-org:admins" "$GLOBDIR/fake-org:uce"
for v in "fake-org:*" "fake-org:adm?ns" "fake-org:[a]dmins" "*" "fake-org:admins,fake-org:*"; do
  check "R3 refused with a matching file in the cwd: '$v'" \
    bash -c "cd '$GLOBDIR' && ! ( source '$REPO/tools/provision-common.sh'; provision::pomerium_groups_valid '$v' )"
done
check "R3 an entry with a newline inside is refused (the renderer would keep it)" \
  bash -c "! ( source '$REPO/tools/provision-common.sh'; provision::pomerium_groups_valid \$'fake-org:a\nfake-org:b' )"
check "R3 validator and renderer share one split (PROVISION_POMERIUM_GROUPS_JQ)" \
  bash -c "[ \"\$(grep -c 'PROVISION_POMERIUM_GROUPS_JQ\"' '$REPO/tools/provision-common.sh')\" -ge 2 ]"
setup r3-obs none
printf 'HOSTNAME=fake.example.test\nEXTERNAL_IP=192.0.2.10\nACME_EMAIL=ops@example.test\nGRAFANA_ALLOWED_GROUPS="fake-org:*"\n' \
  > "$WORK/r3-obs/envs/fake/env.properties"
obs_rc=0
( cd "$GLOBDIR" && STUB_LOG="$WORK/r3-obs/kubectl.log" INFRA_ENVS_ROOT="$WORK/r3-obs/envs" KUBECONFIG=/dev/null \
    PATH="$HERE/stubs:$PATH" "$REPO/tools/k3s/observability.sh" fake ) >"$WORK/r3-obs/output.txt" 2>&1 || obs_rc=$?
check "R3 observability.sh refuses GRAFANA_ALLOWED_GROUPS=fake-org:* run from a dir with fake-org:admins" \
  bash -c "[ $obs_rc = 1 ] && grep -q 'GRAFANA_ALLOWED_GROUPS: .* is not a comma-separated list' '$WORK/r3-obs/output.txt'"

# --- R4. a CSP change keeps the comments of its sibling headers -----------------------------------
setup r4 prod-like.yaml
grafana r4 "" "frame-ancestors 'self' https://portal.example.test"
check "R4 CSP set: the sibling header's head comment stays" grep -q "# keep crawlers out (comment on a sibling header)" "$(routes_file r4)"
check "R4 CSP set: the sibling header's inline comment stays" grep -q "X-Robots-Tag: noindex # inline comment" "$(routes_file r4)"
check "R4 CSP set: the header is there" jqe '.set_response_headers["Content-Security-Policy"] | startswith("frame-ancestors")' <<<"$(catch_all r4 "$G")"
grafana r4 "" ""
check "R4 CSP set then unset: the file is byte for byte the fixture again" cmp -s "$HERE/fixtures/prod-like.yaml" "$(routes_file r4)"

# ===== Round 3 (validator findings on 96e75e9, INFRA-253 comment 17348) ============================
# --- R5. a failed deployment lookup (Forbidden) is an error, not "no deployment" -----------------
setup r5-forbidden open-grafana.yaml
cp "$(routes_file r5-forbidden)" "$WORK/r5-forbidden/before.yaml"
rc=0; STUB_FAIL_GET_DEPLOY=1 grafana r5-forbidden "fake-org:admins" "" || rc=$?
check "R5 get deploy Forbidden: ensure_grafana_pomerium fails (exit $rc)" [ "$rc" -ne 0 ]
check "R5 get deploy Forbidden: says the lookup failed" grep -q "looking up deployment/pomerium-proxy in sso failed" "$WORK/r5-forbidden/output.txt"
check "R5 get deploy Forbidden: routes file byte for byte as before, no rollout" \
  bash -c "cmp -s '$WORK/r5-forbidden/before.yaml' '$(routes_file r5-forbidden)' && ! grep -q 'rollout restart' '$WORK/r5-forbidden/kubectl.log'"
: > "$WORK/r5-forbidden/kubectl.log"
rc=0; grafana r5-forbidden "fake-org:admins" "" || rc=$?
check "R5 lookup recovered, identical rerun: applies, restarts pomerium-proxy, writes the file" \
  bash -c "[ $rc -eq 0 ] && grep -q 'applied secret pomerium-config' '$WORK/r5-forbidden/kubectl.log' && grep -q 'rollout restart deployment/pomerium-proxy' '$WORK/r5-forbidden/kubectl.log' && ! cmp -s '$WORK/r5-forbidden/before.yaml' '$(routes_file r5-forbidden)'"
check "R5 rerun: the file has the policy" jqe '.policy | length == 1' <<<"$(catch_all r5-forbidden "$G")"
# a real NotFound (no Pomerium deployment at all) is still a success with a warning
setup r5-notfound open-grafana.yaml
rc=0; STUB_NO_DEPLOY=1 grafana r5-notfound "fake-org:admins" "" || rc=$?
check "R5 no deployment (NotFound): succeeds, warns, writes the file, no rollout" \
  bash -c "[ $rc -eq 0 ] && grep -q 'nothing restarted' '$WORK/r5-notfound/output.txt' && ! grep -q 'rollout restart' '$WORK/r5-notfound/kubectl.log' && grep -q 'claim/groups: fake-org:admins' '$(routes_file r5-notfound)'"

# --- R6. a refused Ingress apply fails before the route step --------------------------------------
setup r6-ingress open-grafana.yaml
cp "$(routes_file r6-ingress)" "$WORK/r6-ingress/before.yaml"
rc=0; STUB_FAIL_INGRESS_APPLY=1 grafana r6-ingress "fake-org:admins" "" || rc=$?
check "R6 Ingress apply refused: ensure_grafana_pomerium fails (exit $rc)" [ "$rc" -ne 0 ]
check "R6 Ingress apply refused: says so" grep -q "Failed to apply ingress sso/grafana-pomerium" "$WORK/r6-ingress/output.txt"
check "R6 Ingress apply refused: no Secret read or write, no rollout, file as before" \
  bash -c "! grep -qE 'pomerium-config|rollout' '$WORK/r6-ingress/kubectl.log' && cmp -s '$WORK/r6-ingress/before.yaml' '$(routes_file r6-ingress)'"
# as observability.sh calls it: under set -euo pipefail, `ensure_grafana_pomerium || exit 1`
setup r6-callsite open-grafana.yaml
callsite_rc=0
( export PATH="$HERE/stubs:$PATH" STUB_LOG="$WORK/r6-callsite/kubectl.log" INFRA_ENVS_ROOT="$WORK/r6-callsite/envs" \
    ENV_NAME=fake STUB_FAIL_INGRESS_APPLY=1
  bash -c 'set -euo pipefail
    source "$1/tools/provision-common.sh"
    log() { :; }; info() { :; }; warn() { :; }; err() { echo "ERR $*"; }
    GRAFANA_HOST=grafana.fake.example.test NAMESPACE_SSO=sso NAMESPACE_OBSERVABILITY=observability
    CLUSTER_ISSUER=letsencrypt INGRESS_CLASS=traefik GRAFANA_ALLOWED_GROUPS=fake-org:admins grafana_frame_csp=""
    source "$2"
    ensure_grafana_pomerium || exit 1
    echo "AFTER the route step"' _ "$REPO" "$GRAFANA_FN" ) >"$WORK/r6-callsite/output.txt" 2>&1 || callsite_rc=$?
check "R6 call site under set -e with || exit 1: exits 1, never gets past, no route calls" \
  bash -c "[ $callsite_rc = 1 ] && ! grep -q 'AFTER' '$WORK/r6-callsite/output.txt' && ! grep -qE 'pomerium-config|rollout' '$WORK/r6-callsite/kubectl.log'"

# --- R7. a symlinked routes file stays a symlink; the referent is replaced atomically -------------
setup r7 none
mkdir -p "$WORK/r7/shared"
cp "$HERE/fixtures/open-grafana.yaml" "$WORK/r7/shared/routes.yaml"
chmod 640 "$WORK/r7/shared/routes.yaml"
ln -s ../../shared/routes.yaml "$(routes_file r7)"
rc=0; grafana r7 "fake-org:admins" "" || rc=$?
check "R7 relative symlink: succeeds (exit $rc)" [ "$rc" -eq 0 ]
check "R7 relative symlink: still a symlink with the same target text" \
  bash -c "[ -L '$(routes_file r7)' ] && [ \"\$(readlink '$(routes_file r7)')\" = ../../shared/routes.yaml ]"
check "R7 relative symlink: the referent has the new policy and kept mode 640" \
  bash -c "grep -q 'claim/groups: fake-org:admins' '$WORK/r7/shared/routes.yaml' && ! grep -q allow_any_authenticated_user: '$WORK/r7/shared/routes.yaml' && [ \"\$(stat -c %a '$WORK/r7/shared/routes.yaml' 2>/dev/null || stat -f %Lp '$WORK/r7/shared/routes.yaml')\" = 640 ]"
check "R7 relative symlink: no temp file left in either directory" \
  [ -z "$(find "$WORK/r7/shared" "$WORK/r7/envs/fake" -name '.*.yaml.*')" ]
: > "$WORK/r7/kubectl.log"
grafana r7 "fake-org:admins" ""
check "R7 relative symlink, identical rerun: no reload" no_reload_calls r7
# a chain of two relative links
setup r7-chain none
mkdir -p "$WORK/r7-chain/shared/real"
cp "$HERE/fixtures/open-grafana.yaml" "$WORK/r7-chain/shared/real/routes.yaml"
ln -s real/routes.yaml "$WORK/r7-chain/shared/routes.yaml"
ln -s ../../shared/routes.yaml "$(routes_file r7-chain)"
rc=0; grafana r7-chain "fake-org:admins" "" || rc=$?
check "R7 chain of two relative links: both stay links, the final file is updated" \
  bash -c "[ $rc -eq 0 ] && [ -L '$(routes_file r7-chain)' ] && [ -L '$WORK/r7-chain/shared/routes.yaml' ] && grep -q 'claim/groups: fake-org:admins' '$WORK/r7-chain/shared/real/routes.yaml'"
# a symlink loop is refused before any reload
setup r7-loop none
ln -s loop-b.yaml "$WORK/r7-loop/envs/fake/loop-a.yaml"
ln -s loop-a.yaml "$WORK/r7-loop/envs/fake/loop-b.yaml"
ln -s loop-a.yaml "$(routes_file r7-loop)"
rc=0; grafana r7-loop "fake-org:admins" "" || rc=$?
check "R7 symlink loop: fails, no Secret read or write, no rollout, links untouched" \
  bash -c "[ $rc -ne 0 ] && ! grep -qE 'pomerium-config|rollout' '$WORK/r7-loop/kubectl.log' && [ -L '$(routes_file r7-loop)' ]"
check "R7 provision::_resolve_symlinks: absolute target, plain file, missing file" \
  bash -c "source '$REPO/tools/provision-common.sh'; d='$WORK/r7-resolve'; mkdir -p \"\$d\"; : > \"\$d/f\"; ln -sf \"\$d/f\" \"\$d/abs\";
    [ \"\$(provision::_resolve_symlinks \"\$d/abs\")\" = \"\$d/f\" ] && [ \"\$(provision::_resolve_symlinks \"\$d/f\")\" = \"\$d/f\" ] &&
    [ \"\$(provision::_resolve_symlinks \"\$d/none\")\" = \"\$d/none\" ]"
# --- S. header secrets: ${secret:<file>:<key>} in header values (INFRA-263) ----------------------
# The values are DUMMY (fixtures/secrets.sops, printed as they are by stubs/sops); no case may
# show one on stdout or stderr, also under xtrace and in a Helm error that quotes its values.
A_VAL=DUMMY-UCE-ROUTE-A-not-a-real-secret-0001
B_VAL=DUMMY-UCE-ROUTE-B-not-a-real-secret-0002
# setup_s <case> <fixture>: setup, plus the fixture secrets and a private TMPDIR for the case
setup_s() {
  setup "$1" "$2"
  cp -R "$HERE/fixtures/secrets.sops" "$WORK/$1/envs/fake/"
  mkdir -p "$WORK/$1/tmp"
}
s_prelude() { printf 'export TMPDIR=%q; %s' "$WORK/$1/tmp" "${2:-}"; }
no_dummy() { ! grep -q DUMMY "$WORK/$1/output.txt"; }
no_render_left() { [[ -z "$(ls -A "$WORK/$1/tmp")" ]]; }
sops_calls() { grep -c '^sops ' "$WORK/$1/kubectl.log" || true; }
# live_headers <case>: the set_request_headers of the live pomerium-config, as compact JSON
live_headers() { yq -o=json -I=0 '.routes' "$WORK/$1/kubectl.log.secret" | jq -c '[.[] | .set_request_headers // empty]'; }
EXPECT_HEADERS=$(jq -cn --arg a "$A_VAL" --arg b "$B_VAL" \
  '[{"x-pomerium-backend-auth": $a, "X-Other": "plain-value"},
    {"x-pomerium-backend-auth": $b, "Authorization": ("Bearer " + $a)}]')
# shellcheck disable=SC2016
REF_A='${secret:uce-backend-auth.yaml:route-a}'
# variant <case> <sed expression>: the case's routes file edited (a broken reference)
variant() { sed -i.bak "$2" "$(routes_file "$1")" && rm -f "$(routes_file "$1").bak" && cp "$(routes_file "$1")" "$WORK/$1/before.yaml"; }

# S1. resolution: a Grafana change reloads Pomerium with the values; the file keeps its references
setup_s s1 secret-refs.yaml
cp "$(routes_file s1)" "$WORK/s1/before.yaml"
rc=0; PRELUDE="$(s_prelude s1)" grafana s1 "fake-org:admins" "" || rc=$?
check "S1 resolution: the caller succeeds and Pomerium is reloaded" bash -c "[ $rc -eq 0 ] && grep -q 'rollout restart' '$WORK/s1/kubectl.log'"
check "S1 resolution: the live headers are the secrets' values (stringData, data, embedded)" \
  json_eq "$(live_headers s1)" "$EXPECT_HEADERS"
check "S1 resolution: no reference left in the live config" bash -c "! grep -qF '\${secret:' '$WORK/s1/kubectl.log.secret'"
check "S1 resolution: the routes file keeps the references and holds no value" \
  bash -c "grep -qF '$REF_A' '$(routes_file s1)' && ! grep -q DUMMY '$(routes_file s1)'"
check "S1 resolution: the routes file changed only in the Grafana route" \
  json_eq "$(yq -o=json -I=0 '.config.routes | .[0:2]' "$(routes_file s1)")" "$(yq -o=json -I=0 '.config.routes | .[0:2]' "$WORK/s1/before.yaml")"
check "S1 resolution: one decrypt for one secrets file" bash -c "[ \"\$(grep -c '^sops ' '$WORK/s1/kubectl.log')\" -eq 1 ]"
check "S1 resolution: no value on stdout/stderr, no temp copy left" bash -c "! grep -q DUMMY '$WORK/s1/output.txt' && [ -z \"\$(ls -A '$WORK/s1/tmp')\" ]"

# S2. unchanged content: the references are resolved and compared, nothing is written or restarted
cp "$(routes_file s1)" "$WORK/s1/after1.yaml"
cp "$WORK/s1/kubectl.log.secret" "$WORK/s1/live1.yaml"
: > "$WORK/s1/kubectl.log"; : > "$WORK/s1/output.txt"
rc=0; PRELUDE="$(s_prelude s1)" grafana s1 "fake-org:admins" "" || rc=$?
check "S2 unchanged: succeeds, no Secret write, no rollout" bash -c "[ $rc -eq 0 ] && ! grep -qE 'applied secret|annotate|rollout|create secret' '$WORK/s1/kubectl.log'"
check "S2 unchanged: routes file and live config as they were" \
  bash -c "cmp -s '$(routes_file s1)' '$WORK/s1/after1.yaml' && cmp -s '$WORK/s1/kubectl.log.secret' '$WORK/s1/live1.yaml'"
check "S2 unchanged: says so, shows no value" bash -c "grep -q 'unchanged' '$WORK/s1/output.txt' && ! grep -q DUMMY '$WORK/s1/output.txt'"

# S3. a missing key (and other unresolvable references) aborts before any Pomerium Secret or restart
# call (the Ingress of ensure_grafana_pomerium is applied before it)
s_refused() { # <case> <description> <expected message part>
  local c="$1" what="$2" msg="$3" rc=0
  PRELUDE="$(s_prelude "$c")" grafana "$c" "fake-org:admins" "" || rc=$?
  check "$what: the caller fails" test "$rc" -ne 0
  check "$what: no Secret read or write, no rollout" no_reload_calls "$c"
  check "$what: routes file as it was" cmp -s "$(routes_file "$c")" "$WORK/$c/before.yaml"
  check "$what: the error names it ($msg)" grep -qF -- "$msg" "$WORK/$c/output.txt"
  check "$what: no value on stdout/stderr, no temp copy left" bash -c "! grep -q DUMMY '$WORK/$c/output.txt' && [ -z \"\$(ls -A '$WORK/$c/tmp')\" ]"
}
setup_s s3-key secret-refs.yaml; variant s3-key 's/:route-b}/:route-missing}/'
s_refused s3-key "S3 missing key" "no key 'route-missing'"
setup_s s3-empty secret-refs.yaml; variant s3-empty 's/:route-b}/:empty}/'
s_refused s3-empty "S3 empty value" "is empty, not a string or not one line"
setup_s s3-lines secret-refs.yaml; variant s3-lines 's/:route-b}/:two-lines}/'
s_refused s3-lines "S3 multi-line value" "is empty, not a string or not one line"
setup_s s3-file secret-refs.yaml; variant s3-file 's/uce-backend-auth.yaml:route-b/no-such-secret.yaml:route-b/'
s_refused s3-file "S3 missing secrets file" "no-such-secret.yaml does not exist"
setup_s s3-to secret-refs.yaml; variant s3-to 's#to: http://uce-frontend.uce.svc.cluster.local:8080#to: http://${secret:uce-backend-auth.yaml:route-a}#'
s_refused s3-to "S3 reference outside a header value" "config.routes.1.to: a secret reference outside a header value"
setup_s s3-bad secret-refs.yaml; variant s3-bad 's/uce-backend-auth.yaml:route-b}/uce-backend-auth.yaml}/'
s_refused s3-bad "S3 malformed reference" "a malformed secret reference"
setup_s s3-path secret-refs.yaml; variant s3-path 's#uce-backend-auth.yaml:route-b#../../../etc/x.yaml:route-b#'
s_refused s3-path "S3 file outside secrets.sops" "a malformed secret reference"
setup_s s3-sops secret-refs.yaml; cp "$(routes_file s3-sops)" "$WORK/s3-sops/before.yaml"
STUB_FAIL_SOPS=1 s_refused s3-sops "S3 sops cannot decrypt" "sops could not decrypt"

# S4. xtrace on: still no value in the output
setup_s s4 secret-refs.yaml
rc=0; PRELUDE="$(s_prelude s4 'set -x')" grafana s4 "fake-org:admins" "" || rc=$?
check "S4 set -x: resolves and reloads" bash -c "[ $rc -eq 0 ] && grep -q 'rollout restart' '$WORK/s4/kubectl.log'"
check "S4 set -x: traced, but no value in the trace" bash -c "grep -q '^+' '$WORK/s4/output.txt' && ! grep -q DUMMY '$WORK/s4/output.txt'"
check "S4 set -x: the live headers are the values" json_eq "$(live_headers s4)" "$EXPECT_HEADERS"

env_properties() {
  printf 'HOSTNAME=fake.example.test\nEXTERNAL_IP=192.0.2.10\nACME_EMAIL=ops@example.test\n' > "$WORK/$1/envs/fake/env.properties"
}
# S6. apply-pomerium-routes.sh: Helm gets the values, its output never shows one
apply_routes() { # <case> [bash flag | --force]: the script against the stand-ins; stdout+stderr to output.txt
  local dir="$WORK/$1" flag="${2:-}" force=""
  if [[ "$flag" == --force ]]; then force=--force; flag=""; fi
  env_properties "$1"
  ( export PATH="$HERE/stubs:$PATH" STUB_LOG="$dir/kubectl.log" INFRA_ENVS_ROOT="$dir/envs" TMPDIR="$dir/tmp"
    bash ${flag:+"$flag"} "$REPO/tools/k3s/apply-pomerium-routes.sh" fake ${force:+"$force"} ) >>"$dir/output.txt" 2>&1
}
helm_values_headers() { yq -o=json -I=0 '.config.routes' "$WORK/$1/kubectl.log.helm-values" | jq -c '[.[] | .set_request_headers // empty]'; }
# S5. a file without references goes to Helm as it is, with no decrypt
setup_s s5 prod-like.yaml
rc=0; apply_routes s5 || rc=$?
check "S5 no references: Helm gets the routes file itself, no sops call" \
  bash -c "[ $rc -eq 0 ] && grep -qF -- '--values $(routes_file s5)' '$WORK/s5/kubectl.log' && ! grep -q '^sops ' '$WORK/s5/kubectl.log'"

setup_s s6 secret-refs.yaml
rc=0; apply_routes s6 || rc=$?
check "S6 apply: succeeds, upgrades and restarts" bash -c "[ $rc -eq 0 ] && grep -q '^helm upgrade pomerium' '$WORK/s6/kubectl.log' && grep -q 'rollout restart' '$WORK/s6/kubectl.log'"
check "S6 apply: Helm's values carry the resolved headers, no reference" \
  bash -c "[ '$(helm_values_headers s6 2>/dev/null)' = '$(jq -c . <<<"$EXPECT_HEADERS")' ] && ! grep -qF '\${secret:' '$WORK/s6/kubectl.log.helm-values'"
check "S6 apply: no value on a command line (call log), stdout or stderr" \
  bash -c "! grep -q DUMMY '$WORK/s6/kubectl.log' && ! grep -q DUMMY '$WORK/s6/output.txt'"
check "S6 apply: no temp copy left" no_render_left s6
setup_s s6x secret-refs.yaml
rc=0; apply_routes s6x -x || rc=$?
check "S6 apply under bash -x: succeeds, traced, no value in the trace" \
  bash -c "[ $rc -eq 0 ] && grep -q '^+' '$WORK/s6x/output.txt' && ! grep -q DUMMY '$WORK/s6x/output.txt' && ! grep -q DUMMY '$WORK/s6x/kubectl.log'"
check "S6 apply under bash -x: no temp copy left" no_render_left s6x

# S7. a Helm error that quotes the values is not shown; what failed is
setup_s s7 secret-refs.yaml
rc=0; STUB_HELM_FAIL_QUOTING=1 apply_routes s7 --force || rc=$?
check "S7 Helm error: the script fails, no restart" bash -c "[ $rc -ne 0 ] && ! grep -q 'rollout restart' '$WORK/s7/kubectl.log'"
check "S7 Helm error: a message without the values" \
  bash -c "grep -q 'Helm failed (exit 1). Its output is withheld' '$WORK/s7/output.txt' && grep -q 'could not be rendered' '$WORK/s7/output.txt' && ! grep -q DUMMY '$WORK/s7/output.txt'"
check "S7 Helm error: no temp copy left" no_render_left s7

# S8. apply with a missing key: stops before Helm, nothing written
setup_s s8 secret-refs.yaml; variant s8 's/:route-b}/:route-missing}/'
rc=0; apply_routes s8 || rc=$?
check "S8 apply, missing key: fails before any helm upgrade or restart" \
  bash -c "[ $rc -ne 0 ] && ! grep -q '^helm upgrade pomerium' '$WORK/s8/kubectl.log' && ! grep -q 'rollout' '$WORK/s8/kubectl.log' && [ ! -e '$WORK/s8/kubectl.log.helm-values' ]"
check "S8 apply, missing key: names the key, shows no value, leaves no temp copy" \
  bash -c "grep -qF \"no key 'route-missing'\" '$WORK/s8/output.txt' && ! grep -q DUMMY '$WORK/s8/output.txt' && [ -z \"\$(ls -A '$WORK/s8/tmp')\" ]"

# ===== T. the review findings on 8e4d80e (INFRA-263 comment 17584) =================================
# leaks <file...>: whether one of the files holds a dummy value: as text (every value starts with
# DUMMY-UCE-ROUTE, which no escaping changes) or inside base64, at each of the three alignments.
B64_DUMMY="$(printf 'DUMMY-UCE-ROUTE' | base64 | cut -c 1-20)"
B64_DUMMY+="|$(printf 'xDUMMY-UCE-ROUTE' | base64 | cut -c 3-20)"
B64_DUMMY+="|$(printf 'xxDUMMY-UCE-ROUTE' | base64 | cut -c 4-20)"
leaks() { grep -qE "DUMMY|$B64_DUMMY" "$@" 2>/dev/null; }
no_leak() { [[ -e "$1" ]] && ! leaks "$@"; }
for pad in '' x xx xxx; do
  check "T0 the leak check finds base64 at offset ${#pad}" \
    bash -c "printf '%s' '${pad}DUMMY-UCE-ROUTE-A-0001 and more' | base64 | grep -qE '$B64_DUMMY'"
done
# shims <case>: a directory for PATH with jq, yq and mktemp that log their arguments and environment
# (jq, yq) or the path they made (mktemp) and then run the real tool
shims() {
  local d="$WORK/$1/shims" t
  mkdir -p "$d"
  for t in jq yq; do
    printf '#!/bin/bash\n{ printf "%%s\\n" "$@"; env; } >> %q\nexec %q "$@"\n' \
      "$WORK/$1/argv.log" "$(command -v "$t")" > "$d/$t"
  done
  printf '#!/bin/bash\np=$(%q "$@") || exit\nprintf "%%s\\n" "$p" >> %q\nprintf "%%s\\n" "$p"\n' \
    "$(command -v mktemp)" "$WORK/$1/mktemp.log" > "$d/mktemp"
  chmod +x "$d"/*
  : > "$WORK/$1/argv.log"; : > "$WORK/$1/mktemp.log"
}
# files_left <case>: every file a run of the case made with mktemp or put in its TMPDIR, and left
files_left() {
  local p
  { cat "$WORK/$1/mktemp.log" 2>/dev/null; echo "$WORK/$1/tmp"; echo "$WORK/$1/envs/fake"; } | while IFS= read -r p; do
    [[ -e "$p" ]] || continue
    find "$p" -type f -not -path '*/secrets.sops/*' -not -name pomerium-routes.yaml
  done
}
no_leak_on_disk() {
  local f
  while IFS= read -r f; do
    if [[ -n "$f" ]] && leaks "$f"; then return 1; fi
  done < <(files_left "$1")
}

IDENTITY_FN="$WORK/provision_pomerium.sh"
for f in pomerium_secret read_pomerium_secrets upgrade_pomerium upgrade_pomerium_with_secrets provision_pomerium; do
  sed -n "/^$f() {/,/^}\$/p" "$REPO/tools/k3s/identity.sh"
done > "$IDENTITY_FN"
IDENTITY_TRAPS=$(grep '^trap ' "$REPO/tools/k3s/identity.sh" || true)
[[ -s "$IDENTITY_FN" ]] || { echo "provision_pomerium not found in identity.sh" >&2; exit 1; }
# case_script <case> <commands>: a script with the environment of the case, run as a process of its
# own: for signals, and with errexit as the real scripts have it
case_script() {
  local dir="$WORK/$1"
  {
    printf '#!/usr/bin/env bash\nset -euo pipefail\n'
    printf 'export PATH=%q STUB_LOG=%q INFRA_ENVS_ROOT=%q ENV_NAME=fake TMPDIR=%q\n' \
      "$dir/shims:$HERE/stubs:$PATH" "$dir/kubectl.log" "$dir/envs" "$dir/tmp"
    printf 'source %q\n' "$REPO/tools/provision-common.sh"
    printf '%s\n' "$2"
  } > "$dir/script.sh"
}
# identity_script <case>: provision_pomerium as identity.sh calls it (a plain call under set -e)
identity_script() {
  case_script "$1" "$IDENTITY_TRAPS"$'\n''source '"$IDENTITY_FN"'
    log() { echo "[identity] $*"; }; info() { log "$@"; }; warn() { log "WARN $*"; }; err() { log "ERR $*"; }
    ensure_traefik_crds() { :; }
    NAMESPACE_SSO=sso ENVS_ROOT="$INFRA_ENVS_ROOT" AUTH_HOST=auth.fake.example.test DEX_HOST=dex.fake.example.test
    IDENTITY_HOST=identity.fake.example.test DEX_CLIENT_SECRET_POMERIUM=dummy-dex INGRESS_CLASS=traefik CLUSTER_ISSUER=letsencrypt
    provision_pomerium
    echo "AFTER provision_pomerium"'
}
run_script() { bash "$WORK/$1/script.sh" >>"$WORK/$1/output.txt" 2>&1; }
# signalled <case> <signal> <wait at>: runs script.sh of the case and sends the signal to it alone
# while the stand-in waits; sets rc to its exit status. After TERM the stand-in goes on (bash runs a
# trap when the command it waits for has ended); after KILL it waits until signal_done.
signalled() {
  local dir="$WORK/$1" pid i
  # A shell without job control starts a background command with INT ignored: perl undoes that.
  STUB_WAIT_AT="$3" perl -e '$SIG{$_} = "DEFAULT" for qw(INT TERM HUP); exec @ARGV' \
    bash "$dir/script.sh" >>"$dir/output.txt" 2>&1 &
  pid=$!
  for ((i = 0; i < 150; i++)); do
    [[ -e "$dir/kubectl.log.waiting" ]] && break
    sleep 0.1
  done
  check "$1: the stand-in waits ($3)" test -e "$dir/kubectl.log.waiting"
  kill -s "$2" "$pid" 2>/dev/null || true
  [[ "$2" == KILL ]] || : > "$dir/kubectl.log.go"
  rc=0; wait "$pid" 2>/dev/null || rc=$?
}
signal_done() { : > "$WORK/$1/kubectl.log.go"; sleep 0.3; }
setup_t() { setup_s "$1" "$2"; shims "$1"; }
fresh_log() { : > "$WORK/$1/kubectl.log"; : > "$WORK/$1/output.txt"; }

# --- T1. (P1-a) xtrace while the live config holds a credential from before -----------------------
setup_t t1 secret-refs.yaml
cat > "$WORK/t1/kubectl.log.secret" <<'EOF'
authenticate_service_url: https://auth.example.test
previous_setting: DUMMY-UCE-ROUTE-LIVE-0009
routes:
  - from: https://old.example.test
    set_request_headers:
      X-Old: "DUMMY-UCE-ROUTE-\"old\\-0010"
EOF
rc=0; PRELUDE="$(s_prelude t1 'set -x')" grafana t1 "fake-org:admins" "" || rc=$?
check "T1 set -x, live config with a credential: reloads, traced" \
  bash -c "[ $rc -eq 0 ] && grep -q 'rollout restart' '$WORK/t1/kubectl.log' && grep -q '^+' '$WORK/t1/output.txt'"
check "T1 set -x: nothing of the live config in the trace (plain, escaped or base64)" no_leak "$WORK/t1/output.txt"
check "T1 the live config keeps its other settings" \
  [ "$(yq '.previous_setting' "$WORK/t1/kubectl.log.secret")" = DUMMY-UCE-ROUTE-LIVE-0009 ]

# --- T2. (P1-b) a Helm error that quotes a value with a quote and a backslash ----------------------
setup_t t2 secret-refs.yaml; variant t2 's/:route-b}/:quoted}/'
rc=0; STUB_HELM_FAIL_QUOTING=1 apply_routes t2 --force || rc=$?
check "T2 apply, Helm error: fails, no restart" bash -c "[ $rc -ne 0 ] && ! grep -q 'rollout restart' '$WORK/t2/kubectl.log'"
check "T2 apply, Helm error: the escaped value is not shown in any form" no_leak "$WORK/t2/output.txt"
check "T2 apply, Helm error: says that Helm failed" grep -q "Helm failed (exit 1)" "$WORK/t2/output.txt"
rc=0; apply_routes t2 || rc=$?
check "T2 apply: succeeds with the escaped value" [ "$rc" -eq 0 ]
check "T2 apply: the live header is exactly the value" \
  [ "$(yq -r '.routes[1].set_request_headers.x-pomerium-backend-auth' "$WORK/t2/kubectl.log.secret")" = 'DUMMY-UCE-ROUTE-C-"quo\te"-0003' ]
setup_t t2-id secret-refs.yaml; variant t2-id 's/:route-b}/:quoted}/'; identity_script t2-id
rc=0; STUB_HELM_FAIL_QUOTING=1 run_script t2-id || rc=$?
check "T2 identity with a routes file, Helm error: fails, no restart, says so" \
  bash -c "[ $rc -ne 0 ] && ! grep -q AFTER '$WORK/t2-id/output.txt' && ! grep -q 'rollout restart' '$WORK/t2-id/kubectl.log' && grep -q 'Helm failed (exit 1)' '$WORK/t2-id/output.txt'"
check "T2 identity with a routes file, Helm error: no value shown" no_leak "$WORK/t2-id/output.txt"
setup_t t2-live none; identity_script t2-live
LIVE_VALUES="$WORK/live-values.json"
cat > "$LIVE_VALUES" <<'EOF'
{"config": {"sharedSecret": "DUMMY-UCE-ROUTE-S", "routes": [{"from": "https://uce.fake.example.test", "to": "http://u",
  "set_request_headers": {"X-A": "DUMMY-UCE-ROUTE-A-not-a-real-secret-0001"}}]}}
EOF
cp "$LIVE_VALUES" "$WORK/t2-live/kubectl.log.helm-values"
rc=0; STUB_HELM_FAIL_QUOTING=1 run_script t2-live || rc=$?
check "T2 identity without a routes file, Helm error: fails, no restart, says so" \
  bash -c "[ $rc -ne 0 ] && ! grep -q 'rollout restart' '$WORK/t2-live/kubectl.log' && grep -q 'Helm failed (exit 1)' '$WORK/t2-live/output.txt'"
check "T2 identity without a routes file, Helm error: the preserved header is not shown" no_leak "$WORK/t2-live/output.txt"

# --- T3. (P1-c) references are looked for in the decoded scalars -----------------------------------
# t3_variant <case> <YAML scalar>: one route with that scalar as header value
t3_variant() {
  setup_t "$1" none
  {
    printf 'config:\n  routes:\n    - from: https://uce.fake.example.test\n      to: http://u.uce.svc:80\n'
    printf '      set_request_headers:\n        x-pomerium-backend-auth: %s\n' "$2"
  } > "$(routes_file "$1")"
}
live_a() { yq -r '.routes[0].set_request_headers.x-pomerium-backend-auth' "$WORK/$1/kubectl.log.secret" 2>/dev/null; }
n=0
for esc in '"\x24{secret:uce-backend-auth.yaml:route-a}"' \
           '"\u0024\x7bsecret:uce-backend-auth.yaml:route-a}"' \
           $'"$\\\n          {secret:uce-backend-auth.yaml:route-a}"'; do
  n=$((n + 1)); t3_variant "t3-$n" "$esc"
  check "T3 escaped spelling $n: the bytes of the file have no reference" bash -c "! grep -qF '\${secret:' '$(routes_file "t3-$n")'"
  rc=0; apply_routes "t3-$n" || rc=$?
  check "T3 escaped spelling $n: Helm gets the value, not the reference" [ "$rc:$(live_a "t3-$n")" = "0:$A_VAL" ]
done
t3_variant t3-to '"plain"'; variant t3-to 's#to: .*#to: "http://\\x24{secret:uce-backend-auth.yaml:route-a}"#'
rc=0; apply_routes t3-to || rc=$?
check "T3 an escaped reference outside a header value is refused before any Helm upgrade" \
  bash -c "[ $rc -ne 0 ] && grep -q 'a secret reference outside a header value' '$WORK/t3-to/output.txt' && ! grep -q '^helm upgrade pomerium' '$WORK/t3-to/kubectl.log'"
# t3_bad <name> <content>: a routes file that is an error
t3_bad() {
  local rc=0
  setup_t "t3-$1" none; printf '%s\n' "$2" > "$(routes_file "t3-$1")"
  apply_routes "t3-$1" || rc=$?
  check "T3 $1 routes file: an error before any Helm upgrade, Secret write or restart" \
    bash -c "[ $rc -ne 0 ] && grep -q 'nothing applied' '$WORK/t3-$1/output.txt' && ! grep -qE '^helm upgrade pomerium|annotate|rollout' '$WORK/t3-$1/kubectl.log'"
}
t3_bad unparsable 'config: {routes: ['
t3_bad two-documents $'config: {routes: []}\n---\nconfig: {routes: []}'
t3_bad binary-scalar 'config: {routes: [{from: "https://x", set_request_headers: {X: !!binary JHtzZWNyZXQ6YS55YW1sOmJ9}}]}'

# --- T4. (P1-d) signals while Helm, sops or kubectl waits -------------------------------------------
for sig in TERM KILL; do
  c="t4-id-$sig"
  setup_t "$c" secret-refs.yaml; identity_script "$c"
  signalled "$c" "$sig" helm
  check "T4 identity, $sig while Helm waits: no value left on disk" no_leak_on_disk "$c"
  check "T4 identity, $sig while Helm waits: ends, no value in the output" \
    bash -c "[ $rc -ne 0 ] && ! grep -qE 'AFTER|DUMMY' '$WORK/$c/output.txt'"
  signal_done "$c"
  c="t4-live-$sig"
  setup_t "$c" none; identity_script "$c"; cp "$LIVE_VALUES" "$WORK/$c/kubectl.log.helm-values"
  signalled "$c" "$sig" helm
  check "T4 identity without a routes file, $sig while Helm waits: no value left on disk" no_leak_on_disk "$c"
  signal_done "$c"
  # the second secrets file waits when the first is already decrypted
  c="t4-sops-$sig"
  setup_t "$c" secret-refs.yaml; variant "$c" 's/uce-backend-auth.yaml:route-b}/zz-auth.yaml:token}/'
  mv "$WORK/$c/envs/fake/secrets.sops/other-auth.yaml" "$WORK/$c/envs/fake/secrets.sops/zz-auth.yaml"
  case_script "$c" "provision::pomerium_reload_routes sso '$(routes_file "$c")'"
  signalled "$c" "$sig" sops:zz-auth.yaml
  check "T4 $sig while sops waits: no value left on disk" no_leak_on_disk "$c"
  signal_done "$c"
  c="t4-apply-$sig"
  setup_t "$c" secret-refs.yaml
  case_script "$c" "provision::pomerium_reload_routes sso '$(routes_file "$c")'"
  signalled "$c" "$sig" apply
  check "T4 $sig while kubectl apply waits: no value left on disk" no_leak_on_disk "$c"
  signal_done "$c"
done
# A routes file that still has a literal header is staged under a name: the copy is removed on TERM,
# and the caller's traps run and stay as they were.
literal() { variant "$1" 's/plain-value/DUMMY-UCE-ROUTE-L-literal-0005/'; }
ADD_CALL="provision::pomerium_routes_add https://new.fake.example.test http://new.svc:80 sso true true true"
setup_t t4-staged secret-refs.yaml; literal t4-staged
case_script t4-staged "$ADD_CALL"
signalled t4-staged TERM apply
check "T4 TERM during a route change: the script dies of TERM (exit $rc)" [ "$rc" -eq 143 ]
check "T4 TERM during a route change: the staged copy is removed" no_leak_on_disk t4-staged
setup_t t4-traps secret-refs.yaml; literal t4-traps
case_script t4-traps "trap 'echo \"caller EXIT \$?\"' EXIT; trap 'echo \"caller TERM\"; exit 7' TERM
$ADD_CALL; echo AFTER"
signalled t4-traps TERM apply
check "T4 TERM with the caller's own traps: they run, with the caller's exit status" \
  bash -c "[ $rc -eq 7 ] && grep -q '^caller TERM' '$WORK/t4-traps/output.txt' && grep -q '^caller EXIT 7' '$WORK/t4-traps/output.txt' && ! grep -q AFTER '$WORK/t4-traps/output.txt'"
check "T4 TERM with the caller's own traps: the staged copy is removed" no_leak_on_disk t4-traps
setup_t t4-keep secret-refs.yaml
case_script t4-keep "trap 'echo \"caller EXIT it'\\''s\"' EXIT; trap 'echo x' TERM; trap '' HUP
trap -p > '$WORK/t4-keep/traps.before'
$ADD_CALL
provision::pomerium_routes_remove https://new.fake.example.test sso
trap -p > '$WORK/t4-keep/traps.after'"
rc=0; run_script t4-keep || rc=$?
check "T4 a normal run leaves the caller's traps as they were" \
  bash -c "[ $rc -eq 0 ] && [ -s '$WORK/t4-keep/traps.before' ] && cmp -s '$WORK/t4-keep/traps.before' '$WORK/t4-keep/traps.after' && [ \"\$(grep -c 'caller EXIT' '$WORK/t4-keep/output.txt')\" = 1 ]"

# --- T5. (P2-a) the content decides, not the text ----------------------------------------------------
edit_secret() { # <case> <sed expression>: edits only the file in secrets.sops
  local f="$WORK/$1/envs/fake/secrets.sops/uce-backend-auth.yaml"
  sed -i.bak "$2" "$f"; rm -f "$f.bak"
}
restarted() { bash -c "[ $1 -eq 0 ] && grep -q 'rollout restart' '$WORK/$2/kubectl.log'"; }
left_alone() { bash -c "[ $1 -eq 0 ] && ! grep -qE 'applied secret|annotate|rollout' '$WORK/$2/kubectl.log'"; }
t5_grafana() { PRELUDE="$(s_prelude "$1")" grafana "$1" "" ""; }
setup_t t5 secret-refs.yaml
rc=0; apply_routes t5 || rc=$?
check "T5 apply: the first run upgrades and restarts" restarted "$rc" t5
check "T5 apply: no restart is owed after it" [ ! -e "$WORK/t5/kubectl.log.pending" ]
fresh_log t5; rc=0; apply_routes t5 || rc=$?
check "T5 apply: an identical rerun writes and restarts nothing" left_alone "$rc" t5
check "T5 apply: ... and says so" grep -q "(unchanged) - not upgraded, not restarted" "$WORK/t5/output.txt"
variant t5 's/x-pomerium-backend-auth: ${secret:uce-backend-auth.yaml:route-a}/x-pomerium-backend-auth: ${secret:uce-backend-auth.yaml:route-a-copy}/'
check "T5 (the routes file now has the other reference)" grep -q ":route-a-copy}" "$(routes_file t5)"
fresh_log t5; rc=0; apply_routes t5 || rc=$?
check "T5 apply: another reference with the same content is a no-op" left_alone "$rc" t5
fresh_log t5; rc=0; t5_grafana t5 || rc=$?
check "T5 helper: the same content as the live routes is a no-op" left_alone "$rc" t5
fresh_log t5; rc=0
( export PATH="$HERE/stubs:$PATH" STUB_LOG="$WORK/t5/kubectl.log" INFRA_ENVS_ROOT="$WORK/t5/envs"
  bash "$REPO/tools/k3s/apply-pomerium-routes.sh" fake --force ) >>"$WORK/t5/output.txt" 2>&1 || rc=$?
check "T5 apply --force: upgrades and restarts anyway" restarted "$rc" t5
# a helper whose edit leaves the content as it was: the file is written, nothing is restarted
setup_t t5-ref secret-refs.yaml
PRELUDE="$(s_prelude t5-ref)" grafana t5-ref "fake-org:admins" ""
sed 's/:route-a}/:route-a-copy}/' "$(routes_file t5-ref)" > "$WORK/t5-ref/staged.yaml"
fresh_log t5-ref; rc=0
PRELUDE="$(s_prelude t5-ref)" run_new t5-ref provision::_pomerium_routes_commit \
  "$(routes_file t5-ref)" "$WORK/t5-ref/staged.yaml" sso "a reference" || rc=$?
check "T5 helper, another reference with the same content: no Secret write or restart" left_alone "$rc" t5-ref
check "T5 helper, another reference with the same content: the file is written" cmp -s "$(routes_file t5-ref)" "$WORK/t5-ref/staged.yaml"
# rotation: only secrets.sops changes
edit_secret t5 's/real-secret-0001/rotated-0011/'
fresh_log t5; rc=0; t5_grafana t5 || rc=$?
check "T5 helper, a rotated secret with the routes file unchanged: restarts" restarted "$rc" t5
check "T5 helper, a rotated secret: the new value is live" grep -q rotated-0011 "$WORK/t5/kubectl.log.secret"
check "T5 helper, a rotated secret: the routes file is as it was" cmp -s "$(routes_file t5)" "$WORK/t5/before.yaml"
apply_routes t5-ref || true
edit_secret t5-ref 's/real-secret-0001/rotated-0011/'
fresh_log t5-ref; rc=0; apply_routes t5-ref || rc=$?
check "T5 apply, a rotated secret: restarts" restarted "$rc" t5-ref
check "T5 apply, a rotated secret: the new value is live" grep -q rotated-0011 "$WORK/t5-ref/kubectl.log.secret"
# R1 for content: the Secret is live, the restart failed; an identical rerun restarts
edit_secret t5 's/rotated-0011/rotated-0012/'
fresh_log t5; rc=0; STUB_FAIL_ROLLOUT=1 t5_grafana t5 || rc=$?
check "T5 helper, restart refused: fails, the Secret is live" bash -c "[ $rc -ne 0 ] && grep -q rotated-0012 '$WORK/t5/kubectl.log.secret'"
fresh_log t5; rc=0; t5_grafana t5 || rc=$?
check "T5 helper, identical rerun after the failed restart: restarts" restarted "$rc" t5
check "T5 helper, identical rerun after the failed restart: applies" grep -q "applied secret" "$WORK/t5/kubectl.log"
fresh_log t5; rc=0; t5_grafana t5 || rc=$?
check "T5 helper, the run after that: a no-op" left_alone "$rc" t5
setup_t t5-roll secret-refs.yaml
rc=0; STUB_FAIL_ROLLOUT=1 apply_routes t5-roll || rc=$?
check "T5 apply, restart refused: fails" [ "$rc" -ne 0 ]
fresh_log t5-roll; rc=0; apply_routes t5-roll || rc=$?
check "T5 apply, identical rerun after the failed restart: restarts" restarted "$rc" t5-roll
check "T5 apply, identical rerun after the failed restart: upgrades" \
  bash -c "grep '^helm upgrade pomerium' '$WORK/t5-roll/kubectl.log' | grep -qv -- --dry-run"
fresh_log t5-roll; rc=0; STUB_HELM_STATUS=failed apply_routes t5-roll || rc=$?
check "T5 apply, a release that is not deployed is not taken for unchanged" restarted "$rc" t5-roll

# --- T6. (P2-b) a link under secrets.sops ------------------------------------------------------------
LINK_REF='s/uce-backend-auth.yaml:route-b}/linked.yaml:token}/'
setup_t t6-out secret-refs.yaml; variant t6-out "$LINK_REF"
mkdir -p "$WORK/t6-out/outside"; cp "$HERE/fixtures/secrets.sops/other-auth.yaml" "$WORK/t6-out/outside/"
ln -s ../../../outside/other-auth.yaml "$WORK/t6-out/envs/fake/secrets.sops/linked.yaml"
s_refused t6-out "T6 link out of secrets.sops" "is a link to a file outside that directory"
check "T6 link out of secrets.sops: the file outside is never decrypted" \
  bash -c "! grep -qE '^sops .*(linked|other-auth)' '$WORK/t6-out/kubectl.log'"
setup_t t6-dir secret-refs.yaml; variant t6-dir "$LINK_REF"
mkdir -p "$WORK/t6-dir/envs/fake/secrets.sops-old"
cp "$HERE/fixtures/secrets.sops/other-auth.yaml" "$WORK/t6-dir/envs/fake/secrets.sops-old/"
ln -s ../secrets.sops-old/other-auth.yaml "$WORK/t6-dir/envs/fake/secrets.sops/linked.yaml"
s_refused t6-dir "T6 link to a sibling directory with the same prefix" "is a link to a file outside that directory"
setup_t t6-in secret-refs.yaml; variant t6-in "$LINK_REF"
ln -s other-auth.yaml "$WORK/t6-in/envs/fake/secrets.sops/linked.yaml"
mv "$WORK/t6-in/envs/fake/secrets.sops" "$WORK/t6-in/envs/real-sops"
ln -s ../real-sops "$WORK/t6-in/envs/fake/secrets.sops"
rc=0; PRELUDE="$(s_prelude t6-in)" grafana t6-in "fake-org:admins" "" || rc=$?
check "T6 link inside secrets.sops (which is a link itself): resolved" \
  bash -c "[ $rc -eq 0 ] && grep -q DUMMY-UCE-ROUTE-D '$WORK/t6-in/kubectl.log.secret'"

# --- T7. (P2-c) a literal header next to references --------------------------------------------------
# The catch-all of the uce host, which the add and groups calls change, has the literal header.
UCE=https://uce.fake.example.test
t7() { # <name> <call...>
  local c="t7-$1" what="$1" rc=0
  shift
  setup_t "$c" secret-refs.yaml
  variant "$c" 's/x-pomerium-backend-auth: ".*/x-pomerium-backend-auth: DUMMY-UCE-ROUTE-M-literal-0006/'
  PRELUDE="$(s_prelude "$c" "export PATH='$WORK/$c/shims':\"\$PATH\"; set -x")" run_new "$c" "$@" || rc=$?
  check "T7 $what: succeeds and restarts" restarted "$rc" "$c"
  check "T7 $what: the shims saw the calls" test -s "$WORK/$c/argv.log"
  check "T7 $what: the literal header is not in the trace" no_leak "$WORK/$c/output.txt"
  check "T7 $what: nor in an argument or the environment of jq or yq" no_leak "$WORK/$c/argv.log"
  check "T7 $what: it is still in the routes file" grep -q "DUMMY-UCE-ROUTE-M" "$(routes_file "$c")"
}
t7 add provision::pomerium_routes_add "$UCE" http://uce-new.uce.svc:80 sso true true true '{"set_request_headers":{"X-New":"1"}}'
t7 groups provision::pomerium_routes_add_for_groups "$UCE" http://uce-new.uce.svc:80 fake-org:uce sso
t7 remove provision::pomerium_routes_remove https://grafana.fake.example.test sso

# --- T8. provision_pomerium of identity.sh -----------------------------------------------------------
setup_t t8 secret-refs.yaml; identity_script t8
rc=0; run_script t8 || rc=$?
check "T8 identity with references: deploys, restarts and goes on" bash -c "[ $rc -eq 0 ] && grep -q AFTER '$WORK/t8/output.txt' && grep -q 'rollout restart' '$WORK/t8/kubectl.log'"
check "T8 identity with references: no restart is owed after it" [ ! -e "$WORK/t8/kubectl.log.pending" ]
check "T8 identity with references: the live headers are the values" json_eq "$(live_headers t8)" "$EXPECT_HEADERS"
check "T8 identity with references: no value in the output" no_leak "$WORK/t8/output.txt"
check "T8 identity with references: no value in an argument" no_leak "$WORK/t8/kubectl.log" "$WORK/t8/argv.log"
check "T8 identity with references: no value left on disk" no_leak_on_disk t8
setup_t t8-live none; identity_script t8-live; cp "$LIVE_VALUES" "$WORK/t8-live/kubectl.log.helm-values"
rc=0; run_script t8-live || rc=$?
check "T8 identity without a routes file: keeps the live routes with their headers" \
  bash -c "[ $rc -eq 0 ] && [ \"\$(yq -r '.routes[0].set_request_headers.X-A' '$WORK/t8-live/kubectl.log.secret')\" = '$A_VAL' ]"
setup_t t8-lost none; identity_script t8-lost
rc=0; STUB_FAIL_GET_VALUES=1 run_script t8-lost || rc=$?
check "T8 identity, the live routes cannot be read: stops before anything is written" \
  bash -c "[ $rc -ne 0 ] && grep -q 'Cannot read the live routes' '$WORK/t8-lost/output.txt' && ! grep -qE '^helm upgrade|annotate|rollout' '$WORK/t8-lost/kubectl.log'"
setup_t t8-new none; identity_script t8-new
rc=0; STUB_HELM_STATUS=none STUB_NO_SECRET=1 run_script t8-new || rc=$?
check "T8 identity, first install: the bootstrap routes" \
  bash -c "[ $rc -eq 0 ] && grep -q -- '--set-json config.routes=' '$WORK/t8-new/kubectl.log'"
setup_t t8-key secret-refs.yaml; variant t8-key 's/:route-b}/:route-missing}/'; identity_script t8-key
rc=0; run_script t8-key || rc=$?
check "T8 identity, missing key: stops before the Helm upgrade and any Secret write or restart" \
  bash -c "[ $rc -ne 0 ] && grep -q \"no key 'route-missing'\" '$WORK/t8-key/output.txt' && ! grep -qE '^helm upgrade|annotate|rollout' '$WORK/t8-key/kubectl.log'"

# T9. what provision_pomerium reads before it deploys: a failed read is no answer
# stopped <case> <rc> <what> <text>: failed, said so, and changed nothing
stopped() {
  check "$3: stops, nothing applied" bash -c "[ $2 -ne 0 ] && ! grep -q AFTER '$WORK/$1/output.txt' && ! grep -qE '^helm upgrade|annotate|rollout|applied' '$WORK/$1/kubectl.log'"
  check "$3: names the object" grep -qF "$4" "$WORK/$1/output.txt"
}
credentials() { jq -r '.config | "\(.idpClientSecret) \(.cookieSecret) \(.sharedSecret)"' "$WORK/$1/kubectl.log.credentials" 2>/dev/null; }
for how in timeout forbidden; do
  setup_t "t9-$how" secret-refs.yaml; identity_script "t9-$how"
  rc=0; STUB_POMERIUM_SECRETS=$how run_script "t9-$how" || rc=$?
  stopped "t9-$how" "$rc" "T9 pomerium-secrets, $how" "Secret sso/pomerium-secrets"
  setup_t "t9-crd-$how" secret-refs.yaml; identity_script "t9-crd-$how"
  rc=0; STUB_CRD=$how run_script "t9-crd-$how" || rc=$?
  stopped "t9-crd-$how" "$rc" "T9 the Middleware CRD, $how" "CRD middlewares.traefik.io"
done
for how in list-release list-release-garbage; do
  setup_t "t9-$how" none; identity_script "t9-$how"; cp "$LIVE_VALUES" "$WORK/t9-$how/kubectl.log.helm-values"
  rc=0; STUB_FAIL_HELM=$how STUB_NO_SECRET=1 run_script "t9-$how" || rc=$?
  stopped "t9-$how" "$rc" "T9 no Secret, no routes file, helm list fails ($how)" "Could not read the Helm releases in sso"
done
setup_t t9-rel none; identity_script t9-rel; cp "$LIVE_VALUES" "$WORK/t9-rel/kubectl.log.helm-values"
rc=0; STUB_NO_SECRET=1 run_script t9-rel || rc=$?
check "T9 no Secret, no routes file, but a release: keeps the routes of the release, no bootstrap routes" \
  bash -c "[ $rc -eq 0 ] && ! grep -q 'config.routes=' '$WORK/t9-rel/kubectl.log' && [ \"\$(yq -r '.routes[0].set_request_headers.X-A' '$WORK/t9-rel/kubectl.log.secret')\" = '$A_VAL' ]"
setup_t t9-nocrd secret-refs.yaml; identity_script t9-nocrd
rc=0; STUB_CRD=absent run_script t9-nocrd || rc=$?
check "T9 the Middleware CRD is not there: deploys without the Middleware" \
  bash -c "[ $rc -eq 0 ] && grep -q 'middleware.create=false' '$WORK/t9-nocrd/kubectl.log'"
check "T9 pomerium-secrets is not there: two new values, and the client secret of Dex" \
  bash -c '[[ "$1" =~ ^dummy-dex\ ([^ ]{44})\ ([^ ]{44})$ && "${BASH_REMATCH[1]}" != "${BASH_REMATCH[2]}" ]]' _ "$(credentials t9-nocrd)"
setup_t t9-x secret-refs.yaml; identity_script t9-x
sed 's/^ *provision_pomerium$/DEX_CLIENT_SECRET_POMERIUM=DUMMY-UCE-ROUTE-DEX; set -x; provision_pomerium/' "$WORK/t9-x/script.sh" > "$WORK/t9-x/x.sh"
mv "$WORK/t9-x/x.sh" "$WORK/t9-x/script.sh"
rc=0; STUB_POMERIUM_SECRETS=present run_script t9-x || rc=$?
check "T9 pomerium-secrets is there, set -x: deploys with its values, with the Middleware" \
  bash -c '[[ "$1" == "0 DUMMY-UCE-ROUTE-DEX DUMMY-UCE-ROUTE-COOKIE DUMMY-UCE-ROUTE-SHARED" ]] && grep -q "^+" "$2" && ! grep -q middleware.create=false "$3"' \
  _ "$rc $(credentials t9-x)" "$WORK/t9-x/output.txt" "$WORK/t9-x/kubectl.log"
check "T9 set -x: none of them in the trace" no_leak "$WORK/t9-x/output.txt"
check "T9 set -x: none of them in an argument" no_leak "$WORK/t9-x/kubectl.log" "$WORK/t9-x/argv.log"
check "T9 set -x: none of them left on disk" no_leak_on_disk t9-x

for how in incomplete empty; do
  setup_t "t9-$how" secret-refs.yaml; identity_script "t9-$how"
  rc=0; STUB_POMERIUM_SECRETS=$how run_script "t9-$how" || rc=$?
  stopped "t9-$how" "$rc" "T9 pomerium-secrets, cookieSecret $how" "Secret sso/pomerium-secrets is there, but has no usable value for: cookieSecret"
  check "T9 pomerium-secrets, cookieSecret $how: no value shown" no_leak "$WORK/t9-$how/output.txt"
done
# The live credentials win over others in a routes file and in the release's own values, as --set did.
OTHER='{"sharedSecret": "DUMMY-UCE-ROUTE-OLD-Secret", "cookieSecret": "DUMMY-UCE-ROUTE-OLD-Secret", "idpClientSecret": "DUMMY-UCE-ROUTE-OLD-Secret"}'
LIVE="dummy-dex DUMMY-UCE-ROUTE-COOKIE DUMMY-UCE-ROUTE-SHARED"
with_credentials() { # <case>: the routes file gets them too
  C=$OTHER yq -i '.config = (env(C) | . style="") * (.config // {})' "$(routes_file "$1")"
}
setup_t t9-file secret-refs.yaml; with_credentials t9-file; identity_script t9-file
rc=0; STUB_POMERIUM_SECRETS=present run_script t9-file || rc=$?
check "T9 identity, credentials in the routes file: the live ones win" [ "$rc $(credentials t9-file)" = "0 $LIVE" ]
check "T9 identity, credentials in the routes file: says that they are left out" grep -qF "Credentials do not belong in a routes file" "$WORK/t9-file/output.txt"
check "T9 identity, credentials in the routes file: none in the output" no_leak "$WORK/t9-file/output.txt"
check "T9 identity, credentials in the routes file: none in an argument" no_leak "$WORK/t9-file/kubectl.log" "$WORK/t9-file/argv.log"
setup_t t9-own none; identity_script t9-own
C=$OTHER jq '.config += (env.C | fromjson)' "$LIVE_VALUES" > "$WORK/t9-own/kubectl.log.helm-values"
rc=0; STUB_POMERIUM_SECRETS=present run_script t9-own || rc=$?
check "T9 identity, no routes file, other credentials in the release's values: the live ones win" [ "$rc $(credentials t9-own)" = "0 $LIVE" ]
setup_t t9-apply secret-refs.yaml; with_credentials t9-apply
rc=0; apply_routes t9-apply --force || rc=$?
check "T9 apply, credentials in the routes file: they do not reach the release" [ "$rc $(credentials t9-apply)" = "0 " ]
check "T9 apply, credentials in the routes file: says that they are left out" grep -qF "Credentials do not belong in a routes file" "$WORK/t9-apply/output.txt"
# if-changed compares what the upgrade installs: the same arguments in the same order
setup_t t9-same secret-refs.yaml
rc=0; apply_routes t9-same || rc=$?
helm_args() { grep -E '^helm upgrade (--install )?pomerium' "$WORK/t9-same/kubectl.log" | sed 's#/dev/fd/[0-9]*#FD#g' | "$@"; }
check "T9 apply: the comparison and the upgrade give Helm the same arguments in the same order" \
  bash -c '[[ "$1" == 0 && -n "$2" && "$2" == "$3" ]]' _ "$rc" \
  "$(helm_args grep -v -- --dry-run=client)" "$(helm_args sed -n 's/ --dry-run=client -o json//p')"
# Two values files that set the same route: the caller's wins over SOURCE, in the upgrade and in the comparison.
routes_to() { printf 'config: {routes: [{from: "https://a.example.test", to: "http://%s"}]}\n' "$2" > "$WORK/$1"; }
live_to() { yq -r '.routes[0].to' "$WORK/t9-order/kubectl.log.secret" 2>/dev/null; }
order() { # <always|if-changed>: its exit status
  local rc=0
  PRELUDE="$(s_prelude t9-order)" run_new t9-order provision::pomerium_upgrade "$1" "$WORK/t9-order/source.yaml" sso \
    upgrade --install pomerium "$REPO/charts/pomerium" -n sso --values "$WORK/t9-order/caller.yaml" || rc=$?
  echo "$rc"
}
setup_t t9-order none; routes_to t9-order/source.yaml source-1; routes_to t9-order/caller.yaml caller-1
check "T9 two values files: the caller's wins over the routes file in the upgrade" test "$(order always) $(live_to)" = "0 http://caller-1"
run_new t9-order provision::pomerium_restart_done sso
routes_to t9-order/source.yaml source-2
check "T9 two values files: another value that the caller's hides is no change for the comparison" test "$(order if-changed) $(live_to)" = "2 http://caller-1"
routes_to t9-order/caller.yaml caller-2
check "T9 two values files: another value of the caller's is a change, and goes live" test "$(order if-changed) $(live_to)" = "0 http://caller-2"

# ===== U. the review of dd77dc7 (INFRA-263 comment 21762) ===========================================
WRITES='applied secret|annotate|rollout|^helm upgrade pomerium|^helm upgrade --install'
untouched() { [[ "$(grep -E "$WRITES" "$WORK/$1/kubectl.log" | grep -cv -- --dry-run)" == 0 ]]; }
owed() { [[ -e "$WORK/$1/kubectl.log.pending" ]]; }
upgrades() { grep -E '^helm upgrade (--install )?pomerium' "$WORK/$1/kubectl.log" | grep -cv -- --dry-run || true; }
says() { grep -qF -- "$2" "$WORK/$1/output.txt"; }
# refused <case> <rc> <what> <message>: failed, nothing written, says why, no value shown
refused() {
  check "$3: fails" [ "$2" -ne 0 ]
  check "$3: nothing is written or restarted" untouched "$1"
  check "$3: says so ($4)" says "$1" "$4"
  check "$3: no value shown" no_leak "$WORK/$1/output.txt"
}

# --- U1. one resolution per run --------------------------------------------------------------------
setup_t u1 secret-refs.yaml
rc=0; STUB_FAIL_SOPS_AFTER=1 apply_routes u1 || rc=$?
check "U1 apply, sops works once only: upgrades and restarts" restarted "$rc" u1
check "U1 apply: one decrypt for the check, the comparison and the upgrade" [ "$(sops_calls u1)" = 1 ]
setup_t u1-id secret-refs.yaml; identity_script u1-id
rc=0; STUB_FAIL_SOPS_AFTER=1 run_script u1-id || rc=$?
check "U1 identity, sops works once only: upgrades and restarts" restarted "$rc" u1-id
check "U1 identity: one decrypt" [ "$(sops_calls u1-id)" = 1 ]
setup_t u1-no secret-refs.yaml
rc=0; STUB_FAIL_SOPS=1 apply_routes u1-no || rc=$?
refused u1-no "$rc" "U1 apply, sops fails" "sops could not decrypt"
setup_t u1-noid secret-refs.yaml; identity_script u1-noid
rc=0; STUB_FAIL_SOPS=1 run_script u1-noid || rc=$?
refused u1-noid "$rc" "U1 identity, sops fails" "sops could not decrypt"

# --- U2. the restart is owed until the rollout has finished ------------------------------------------
setup_t u2 secret-refs.yaml
rc=0; STUB_FAIL_STATUS=1 apply_routes u2 || rc=$?
check "U2 apply, the rollout does not finish: a warning, as before" bash -c "[ $rc -eq 0 ] && grep -q 'is not known to have finished' '$WORK/u2/output.txt'"
check "U2 apply, the rollout does not finish: the restart is still owed" owed u2
fresh_log u2; rc=0; apply_routes u2 || rc=$?
check "U2 apply, identical rerun: restarts" restarted "$rc" u2
check "U2 apply, identical rerun: nothing owed after it" bash -c "[ ! -e '$WORK/u2/kubectl.log.pending' ]"
setup_t u2-h secret-refs.yaml; cp "$(routes_file u2-h)" "$WORK/u2-h/before.yaml"
rc=0; STUB_FAIL_STATUS=1 PRELUDE="$(s_prelude u2-h)" grafana u2-h "fake-org:admins" "" || rc=$?
check "U2 helper, the rollout does not finish: fails and says so" bash -c "[ $rc -ne 0 ] && grep -q 'is not known to have finished' '$WORK/u2-h/output.txt'"
check "U2 helper, the rollout does not finish: the restart is still owed" owed u2-h
check "U2 helper, the rollout does not finish: the routes file is as it was" cmp -s "$(routes_file u2-h)" "$WORK/u2-h/before.yaml"
fresh_log u2-h; rc=0; PRELUDE="$(s_prelude u2-h)" grafana u2-h "fake-org:admins" "" || rc=$?
check "U2 helper, identical rerun: restarts" restarted "$rc" u2-h
check "U2 helper, identical rerun: writes the routes file, nothing owed" \
  bash -c "grep -q 'claim/groups: fake-org:admins' '$(routes_file u2-h)' && [ ! -e '$WORK/u2-h/kubectl.log.pending' ]"
setup_t u2-id secret-refs.yaml; identity_script u2-id
rc=0; STUB_FAIL_STATUS=1 run_script u2-id || rc=$?
check "U2 identity, the rollout does not finish: warns and goes on, the restart is owed" \
  bash -c "[ $rc -eq 0 ] && grep -q 'restart refused, or not known to have finished' '$WORK/u2-id/output.txt' && [ -e '$WORK/u2-id/kubectl.log.pending' ]"

# --- U3. what "unchanged" compares -------------------------------------------------------------------
setup_t u3 secret-refs.yaml
apply_routes u3 || true
# u3 <what>: after a change to the live state, the same run upgrades and restarts; then it is a no-op
u3() {
  local rc=0
  fresh_log u3; apply_routes u3 || rc=$?
  check "U3 $1: upgrades and restarts" restarted "$rc" u3
  rc=0; fresh_log u3; apply_routes u3 || rc=$?
  check "U3 $1: the run after that is a no-op" left_alone "$rc" u3
}
yq -i '.authenticate_service_url = "https://other.example.test"' "$WORK/u3/kubectl.log.secret"
u3 "another setting of the live config.yaml differs"
yq -i '.by_hand = true' "$WORK/u3/kubectl.log.secret"
u3 "the live config.yaml has a setting more"
image=$(cat "$WORK/u3/kubectl.log.image")
printf '%s' "${image%?}" > "$WORK/u3/kubectl.log.image"
u3 "the live image is a part of the manifest's"
printf '%s0' "$image" > "$WORK/u3/kubectl.log.image"
u3 "the manifest's image is a part of the live one"
rm -f "$WORK/u3/kubectl.log.secret"
STUB_NO_SECRET=1 u3 "no live Secret"
for state in '.status.observedGeneration = 1' '.status.updatedReplicas = 0' 'del(.status.availableReplicas)' \
             '.status.replicas = 2' 'del(.status)'; do
  fresh_log u3; rc=0; STUB_DEPLOY_STATUS="$state" apply_routes u3 || rc=$?
  check "U3 a rollout that is not complete ($state): upgrades and restarts" restarted "$rc" u3
done
fresh_log u3; rc=0; STUB_FAIL_SECRET_READ=1 apply_routes u3 || rc=$?
refused u3 "$rc" "U3 the live Secret cannot be read" "Could not compare"
fresh_log u3; rc=0; STUB_FAIL_SECRET_READ=1 apply_routes u3 --force || rc=$?
refused u3 "$rc" "U3 the live Secret cannot be read, --force" "Cannot read or annotate"
yq -i '.by_hand = true' "$WORK/u3/kubectl.log.secret"
fresh_log u3; rc=0; STUB_FAIL_ANNOTATE=1 apply_routes u3 || rc=$?
check "U3 the note cannot be written: fails before the upgrade" bash -c "[ $rc -ne 0 ] && ! grep -q rollout '$WORK/u3/kubectl.log'"
check "U3 the note cannot be written: no upgrade" [ "$(upgrades u3)" = 0 ]

# --- U4. a read that fails ---------------------------------------------------------------------------
setup_t u4-live secret-refs.yaml
rc=0; STUB_FAIL_GET_VALUES=quoting apply_routes u4-live || rc=$?
refused u4-live "$rc" "U4 apply, the live routes cannot be read" "Cannot read the live routes"
setup_t u4-odd secret-refs.yaml
printf 'config: {routes: DUMMY-UCE-ROUTE-I-not-a-list-0022}\n' > "$WORK/u4-odd/kubectl.log.helm-values"
rc=0; apply_routes u4-odd || rc=$?
refused u4-odd "$rc" "U4 apply, the live routes are not a list" "Cannot read the live routes"
setup_t u4-image secret-refs.yaml
rc=0; STUB_FAIL_IMAGE=1 apply_routes u4-image || rc=$?
refused u4-image "$rc" "U4 apply, the live image cannot be read" "Cannot read the image"
setup_t u4-secret none; identity_script u4-secret; cp "$LIVE_VALUES" "$WORK/u4-secret/kubectl.log.helm-values"
rc=0; STUB_FAIL_SECRET_READ=1 run_script u4-secret || rc=$?
refused u4-secret "$rc" "U4 identity without a routes file, the Secret cannot be read" "Cannot read secret sso/pomerium-config"
setup_t u4-rel none; identity_script u4-rel
rc=0; STUB_FAIL_GET_VALUES=quoting run_script u4-rel || rc=$?
refused u4-rel "$rc" "U4 identity without a routes file, the release cannot be read" "Cannot read the live routes"
setup_t u4-none none; identity_script u4-none
rc=0; run_script u4-none || rc=$?
check "U4 identity, the release was read and has no routes: warns and goes on" \
  bash -c "[ $rc -eq 0 ] && grep -q 'has no routes' '$WORK/u4-none/output.txt' && grep -q 'rollout restart' '$WORK/u4-none/kubectl.log'"

# --- U5. routes from the release ---------------------------------------------------------------------
setup_t u5 none; identity_script u5
sed 's/DUMMY-UCE-ROUTE-A[^"]*/Bearer ${secret:uce-backend-auth.yaml:route-a}/' "$LIVE_VALUES" > "$WORK/u5/kubectl.log.helm-values"
check "U5 (the release holds a reference)" grep -qF "$REF_A" "$WORK/u5/kubectl.log.helm-values"
rc=0; run_script u5 || rc=$?
refused u5 "$rc" "U5 identity, an unresolved reference in the release" "hold an unresolved secret reference"
setup_t u5-rc3 none; identity_script u5-rc3; cp "$LIVE_VALUES" "$WORK/u5-rc3/kubectl.log.helm-values"
rc=0; STUB_HELM_FAIL_QUOTING=1 STUB_HELM_EXIT=3 run_script u5-rc3 || rc=$?
check "U5 identity, Helm exits with 3: fails, no restart" bash -c "[ $rc -ne 0 ] && ! grep -q rollout '$WORK/u5-rc3/kubectl.log'"
check "U5 identity, Helm exits with 3: one upgrade only" [ "$(upgrades u5-rc3)" = 1 ]

# --- U6. signals to the shell alone --------------------------------------------------------------------
code() { case "$1" in INT) echo 130 ;; TERM) echo 143 ;; HUP) echo 129 ;; esac; }
# u6 <case> <signal> <wait at> <exit status> <what>: during sops nothing may follow at all, later no restart
u6() {
  signalled "$1" "$2" "$3"
  sleep 0.3
  check "U6 $5, $2 at ${3%%:*}: ends with $4 (got $rc)" [ "$rc" -eq "$4" ]
  if [[ "$3" == sops:* ]]; then check "U6 $5, $2 at sops: nothing is applied" untouched "$1"
  else check "U6 $5, $2 at $3: no restart" bash -c "! grep -q rollout '$WORK/$1/kubectl.log'"; fi
  check "U6 $5, $2 at ${3%%:*}: does not go on, no value shown" bash -c "! grep -qE 'AFTER|DUMMY' '$WORK/$1/output.txt'"
  check "U6 $5, $2 at ${3%%:*}: no value left on disk" no_leak_on_disk "$1"
}
SOPS_WAIT=sops:uce-backend-auth.yaml
for sig in INT TERM HUP; do
  for at in "$SOPS_WAIT" helm; do
    c="u6-apply-$sig-${at%%:*}"
    setup_t "$c" secret-refs.yaml; env_properties "$c"
    case_script "$c" "exec bash '$REPO/tools/k3s/apply-pomerium-routes.sh' fake"
    u6 "$c" "$sig" "$at" "$(code "$sig")" "apply"
    c="u6-id-$sig-${at%%:*}"
    setup_t "$c" secret-refs.yaml; identity_script "$c"
    u6 "$c" "$sig" "$at" "$(code "$sig")" "identity"
  done
  for at in "$SOPS_WAIT" apply; do
    for own in none exits returns; do
      c="u6-help-$sig-${at%%:*}-$own"
      setup_t "$c" secret-refs.yaml; cp "$(routes_file "$c")" "$WORK/$c/before.yaml"
      case "$own" in
        none) line=''; want=$(code "$sig") ;;
        exits) line="trap 'echo \"caller $sig\" >&2; exit 7' $sig"; want=7 ;;
        returns) line="trap 'echo \"caller $sig\" >&2' $sig"; want=$(code "$sig") ;;
      esac
      # The trap writes to stderr: stdout may be redirected in the function that is interrupted.
      # The call is as most callers have it: in an if, which switches errexit off
      case_script "$c" "$line
if $ADD_CALL; then echo AFTER; else echo AFTER; fi; echo AFTER"
      u6 "$c" "$sig" "$at" "$want" "helper, the caller's trap: $own"
      check "U6 helper, the caller's trap: $own, $sig at ${at%%:*}: the routes file is as it was" \
        cmp -s "$(routes_file "$c")" "$WORK/$c/before.yaml"
      [[ "$own" == none ]] || check "U6 helper, the caller's trap: $own, $sig at ${at%%:*}: it ran once" \
        [ "$(grep -c "^caller $sig" "$WORK/$c/output.txt")" = 1 ]
    done
  done
  # called directly, without the staged copy that guards the callers above
  c="u6-direct-$sig"
  setup_t "$c" secret-refs.yaml
  case_script "$c" "trap 'echo \"caller $sig\"' $sig
provision::pomerium_reload_routes sso '$(routes_file "$c")'; echo AFTER"
  u6 "$c" "$sig" "$SOPS_WAIT" "$(code "$sig")" "reload called directly"
done

# --- U7. an inherited SHELLOPTS=allexport ----------------------------------------------------------------
setup_t u7 secret-refs.yaml
variant u7 's/x-pomerium-backend-auth: ".*/x-pomerium-backend-auth: DUMMY-UCE-ROUTE-M-literal-0006/'
case_script u7 "provision::pomerium_routes_add '$UCE' http://uce-new.uce.svc:80 sso true true true"
rc=0; env SHELLOPTS=allexport bash "$WORK/u7/script.sh" >>"$WORK/u7/output.txt" 2>&1 || rc=$?
check "U7 allexport: succeeds and restarts" restarted "$rc" u7
check "U7 allexport: a literal header is not in the environment of jq or yq" no_leak "$WORK/u7/argv.log"

# ===== V. the review of a7107fd ========================================================================
# --- V1. YAML that yq and Helm read differently ----------------------------------------------------------
# v1_routes <case> <first header lines> <second header lines>: two routes, each with its header lines
v1_routes() {
  setup_t "$1" none
  {
    printf 'config:\n  routes:\n'
    printf '    - from: https://a.fake.example.test\n      to: http://a.svc:80\n      set_request_headers%s\n' "$2"
    printf '    - from: https://b.fake.example.test\n      to: http://b.svc:80\n      set_request_headers%s\n' "$3"
  } > "$(routes_file "$1")"
  cp "$(routes_file "$1")" "$WORK/$1/before.yaml"
}
# v1_refused <case> <what> <message>: by the script and by a helper; the file stays as it is
v1_refused() {
  local rc=0
  apply_routes "$1" || rc=$?
  refused "$1" "$rc" "V1 apply, $2" "$3"
  fresh_log "$1"; rc=0; PRELUDE="$(s_prelude "$1")" run_new "$1" provision::pomerium_routes_add "$NEW" http://new.svc:80 || rc=$?
  refused "$1" "$rc" "V1 helper, $2" "$3"
  check "V1 helper, $2: the routes file is as it was" cmp -s "$(routes_file "$1")" "$WORK/$1/before.yaml"
}
NEW=https://new.fake.example.test
# shellcheck disable=SC2016
REF_B='${secret:uce-backend-auth.yaml:route-b}'
KEY=x-pomerium-backend-auth
MERGE_MSG="write the headers out in each route"
v1_routes v1-merge ": &h
        $KEY: $REF_A" ":
        $KEY: $REF_B
        <<: *h"
v1_refused v1-merge "a merge key after the header it replaces" "$MERGE_MSG"
v1_routes v1-lost ": &h
        $KEY: $REF_A" ":
        $KEY: \${secret:uce-backend-auth.yaml:route-missing}
        <<: *h"
v1_refused v1-lost "a merge key that hides a missing secret key" "$MERGE_MSG"
v1_routes v1-first ": &h
        $KEY: $REF_A" ":
        <<: *h
        X-Other: plain-value"
v1_refused v1-first "a merge key before the headers" "$MERGE_MSG"
for plain in yes Off 010; do
  v1_routes "v1-$plain" ":
        $KEY: $REF_A" ":
        X-Plain: $plain"
  v1_refused "v1-$plain" "an unquoted $plain" "or quote the value"
done
v1_routes v1-quoted ":
        $KEY: $REF_A" ":
        X-Plain: \"yes\"
        X-Number: '010'"
rc=0; apply_routes v1-quoted || rc=$?
check "V1 apply, a quoted yes and 010: applied as they are" \
  json_eq "$rc $(live_headers v1-quoted)" "0 [{\"$KEY\":\"$A_VAL\"},{\"X-Plain\":\"yes\",\"X-Number\":\"010\"}]"
v1_routes v1-alias ": &h
        $KEY: &v $REF_A" ": *h
    - from: https://c.fake.example.test
      to: http://c.svc:80
      set_request_headers: {$KEY: \"$REF_B\", X-Copy: *v}"
ALIAS_WANT="[{\"$KEY\":\"$A_VAL\"},{\"$KEY\":\"$A_VAL\"},{\"$KEY\":\"$B_VAL\",\"X-Copy\":\"$A_VAL\"}]"
rc=0; apply_routes v1-alias || rc=$?
check "V1 apply, anchors and aliases: each route has its own value" json_eq "$rc $(live_headers v1-alias)" "0 $ALIAS_WANT"
# Without references such a file works as before: Helm gets it as it is, the helper gives what YAML says
v1_routes v1-plain ": &h
        X-A: first" ":
        X-A: second
        X-Plain: yes
        <<: *h"
rc=0; apply_routes v1-plain || rc=$?
check "V1 apply, a merge key without references: succeeds, Helm reads the file itself" \
  bash -c "[ $rc -eq 0 ] && grep -qF -- '--values $(routes_file v1-plain)' '$WORK/v1-plain/kubectl.log'"
v1_routes v1-help ": &h
        X-A: first" ":
        X-A: second
        <<: *h"
rc=0; PRELUDE="$(s_prelude v1-help)" run_new v1-help provision::pomerium_reload_routes sso "$(routes_file v1-help)" || rc=$?
check "V1 helper, a merge key without references: the header that is written out stays" \
  json_eq "$rc $(live_headers v1-help)" '0 [{"X-A":"first"},{"X-A":"second"}]'

# --- V2. equal, different, could not compare ---------------------------------------------------------------
setup_t v2 secret-refs.yaml
apply_routes v2 || true
# v2 <what> <VAR=value>: with the live state equal, one failing call stops the run; --force goes on
v2() {
  local rc=0
  fresh_log v2; export "${2?}"; apply_routes v2 || rc=$?
  refused v2 "$rc" "V2 $1" "Could not compare the routes with what is live"
  check "V2 $1: names the way out" says v2 "--force upgrades and restarts without comparing"
  if [[ "${3:-}" != no-force ]]; then
    rc=0; fresh_log v2; apply_routes v2 --force || rc=$?
    check "V2 $1, --force: upgrades and restarts" restarted "$rc" v2
  fi
  unset "${2%%=*}"
}
v2 "the Helm dry run fails" STUB_FAIL_HELM=dry-run
v2 "the Helm dry run gives no JSON" STUB_FAIL_HELM=dry-run-garbage
v2 "helm get manifest fails" STUB_FAIL_HELM=manifest
v2 "helm get manifest gives no YAML" STUB_FAIL_HELM=manifest-garbage
v2 "helm list fails" STUB_FAIL_HELM=list-json
v2 "helm list gives no JSON" STUB_FAIL_HELM=list-json-garbage
v2 "the live Deployment cannot be read" STUB_FAIL_LIVE_DEPLOY=1
v2 "the live Secret cannot be read" STUB_FAIL_SECRET_READ=1 no-force   # --force needs its note: U3
fresh_log v2; rc=0; apply_routes v2 || rc=$?
check "V2 every call works again: a no-op" left_alone "$rc" v2
# jq or yq that fails in the comparison: a shim that fails when its program is the one compared with
for tool in jq yq; do
  c="v2-$tool"; setup_t "$c" secret-refs.yaml
  case "$tool" in jq) mark='def images' ;; yq) mark='from_yaml' ;; esac
  printf '#!/bin/bash\ncase "$*" in *%q*) cat >/dev/null; exit 5 ;; esac\nexec %q "$@"\n' "$mark" "$(command -v "$tool")" > "$WORK/$c/shims/$tool"
  case_script "$c" "exec bash '$REPO/tools/k3s/apply-pomerium-routes.sh' fake"; env_properties "$c"
  rc=0; run_script "$c" || rc=$?
  refused "$c" "$rc" "V2 $tool fails" "Could not compare the routes with what is live"
done
# Nothing there yet is a difference, not a failure
V2_CALL="provision::pomerium_upgrade if-changed"
v2_new() { # <case> <what> <VAR=value>
  local rc=0
  setup_t "$1" secret-refs.yaml
  case_script "$1" "rc=0; $V2_CALL '$(routes_file "$1")' sso upgrade --install pomerium '$REPO/charts/pomerium' -n sso || rc=\$?; echo \"rc=\$rc\""
  ( export "${3?}"; run_script "$1" ) || rc=$?
  check "V2 $2: upgrades" bash -c "[ $rc -eq 0 ] && grep -qx 'rc=0' '$WORK/$1/output.txt'"
  check "V2 $2: one upgrade" [ "$(upgrades "$1")" = 1 ]
}
v2_new v2-norel "no release" STUB_HELM_STATUS=none
v2_new v2-nosecret "no live Secret" STUB_NO_SECRET=1
v2_new v2-nodeploy "no Deployment" STUB_NO_DEPLOY=1

# --- V2b. apply-pomerium-routes.sh: a failed lookup of Pomerium itself is not "not installed" (INFRA-315) ---
setup_t v2b secret-refs.yaml
# v2b <what> <VAR=value> <message>: stops before any upgrade, also with --force, with that message only
v2b() {
  local force rc
  for force in "" --force; do
    fresh_log v2b; rc=0
    ( export "${2?}"; apply_routes v2b $force ) || rc=$?
    check "V2b $1${force:+, $force}: stops, upgrades nothing" bash -c "[ $rc -ne 0 ] && ! grep -qE '^helm upgrade|rollout|applied' '$WORK/v2b/kubectl.log'"
    check "V2b $1${force:+, $force}: says '$3'" says v2b "$3"
  done
  if [[ "$3" == "Could not read"* ]]; then
    check "V2b $1: not reported as missing" bash -c "! grep -qE 'is not installed in|not found in namespace' '$WORK/v2b/output.txt'"
  fi
}
v2b "the Deployment cannot be read" STUB_FAIL_GET_DEPLOY=1 "Could not read Deployment sso/pomerium-proxy"
v2b "helm list fails" STUB_FAIL_HELM=list-release "Could not read the Helm releases in sso"
v2b "helm list gives no JSON" STUB_FAIL_HELM=list-release-garbage "Could not read the Helm releases in sso"
v2b "no Deployment" STUB_NO_DEPLOY=1 "Pomerium is not installed in namespace: sso"
v2b "no release" STUB_HELM_STATUS=none "release 'pomerium' not found in namespace: sso"
fresh_log v2b; rc=0; apply_routes v2b || rc=$?
check "V2b both are there: upgrades" bash -c "[ $rc -eq 0 ] && grep -q '^helm upgrade pomerium' '$WORK/v2b/kubectl.log'"

# --- V3. a helper that changes nothing, while a restart is owed -------------------------------------------
v3_same() { run_new "$1" provision::pomerium_routes_add "$NEW" http://new.svc:80; }
setup_s v3 prod-like.yaml
rc=0; STUB_FAIL_ROLLOUT=1 v3_same v3 || rc=$?
check "V3 (the first run: the Secret is written, the restart refused)" bash -c "[ $rc -ne 0 ] && [ -e '$WORK/v3/kubectl.log.pending' ]"
# The operator puts the route in the file by hand, or a later apply did: the text is now unchanged
rm -f "$WORK/v3/kubectl.log.pending"; v3_same v3 || true
: > "$WORK/v3/kubectl.log.pending"; cp "$(routes_file v3)" "$WORK/v3/before.yaml"
fresh_log v3; rc=0; STUB_FAIL_ROLLOUT=1 v3_same v3 || rc=$?
check "V3 owed, the restart is refused: fails" [ "$rc" -ne 0 ]
check "V3 owed, the restart is refused: still owed" owed v3
fresh_log v3; rc=0; STUB_FAIL_STATUS=1 v3_same v3 || rc=$?
check "V3 owed, the rollout does not finish: fails, still owed" bash -c "[ $rc -ne 0 ] && [ -e '$WORK/v3/kubectl.log.pending' ]"
fresh_log v3; rc=0; v3_same v3 || rc=$?
check "V3 owed: restarts" restarted "$rc" v3
check "V3 owed: no longer owed, and says so" bash -c "[ ! -e '$WORK/v3/kubectl.log.pending' ] && grep -q 'as an earlier run still owed' '$WORK/v3/output.txt'"
check "V3 owed: the live routes are neither read nor written, the file is as it was" \
  bash -c "! grep -qE 'pomerium-config.* -o (json( |\$)|.*config)|applied secret' '$WORK/v3/kubectl.log' && cmp -s '$(routes_file v3)' '$WORK/v3/before.yaml'"
fresh_log v3; rc=0; v3_same v3 || rc=$?
check "V3 not owed: nothing is done" bash -c "[ $rc -eq 0 ] && ! grep -qE 'annotate|rollout' '$WORK/v3/kubectl.log'"
: > "$WORK/v3/kubectl.log.pending"
fresh_log v3; rc=0; STUB_FAIL_SECRET_READ=1 v3_same v3 || rc=$?
check "V3 the annotation cannot be read: succeeds without a restart" left_alone "$rc" v3
check "V3 the annotation cannot be read: warns that it is not known" says v3 "not known whether an earlier run still owes Pomerium a restart"
fresh_log v3; rc=0; run_new v3 provision::pomerium_routes_remove https://nothing.fake.example.test sso || rc=$?
check "V3 owed, remove of a host without a route: restarts" restarted "$rc" v3

# --- V4. Helm creates the Secret and the run is interrupted ------------------------------------------------
for sig in INT TERM KILL; do
  c="v4-$sig"; setup_t "$c" secret-refs.yaml; env_properties "$c"
  case_script "$c" "exec bash '$REPO/tools/k3s/apply-pomerium-routes.sh' fake"
  STUB_NO_SECRET=1 signalled "$c" "$sig" helm
  signal_done "$c"
  check "V4 $sig while Helm creates the Secret: it is there, not restarted" \
    bash -c "[ -e '$WORK/$c/kubectl.log.secret' ] && ! grep -q rollout '$WORK/$c/kubectl.log'"
  fresh_log "$c"; rc=0; apply_routes "$c" || rc=$?
  check "V4 $sig while Helm creates the Secret: the next run restarts" restarted "$rc" "$c"
done

# --- V5. a caller's trap that returns; a signal in the first step -------------------------------------------
# v5 <case> <signal> <wait at> <trap body> <commands>: ends with the signal's status, nothing follows
v5() {
  setup_t "$1" secret-refs.yaml; cp "$(routes_file "$1")" "$WORK/$1/before.yaml"
  case_script "$1" "trap 'echo \"caller $2\" >&2; $4' $2
f() { $5; }
if f; then echo AFTER; else echo AFTER; fi; echo AFTER"
  u6 "$1" "$2" "$3" "$(code "$2")" "V5 a trap with '$4' ($1)"
  check "V5 $1: the caller's trap ran once" [ "$(grep -c "^caller $2" "$WORK/$1/output.txt")" = 1 ]
}
for sig in INT TERM HUP; do
  v5 "v5-return-$sig" "$sig" "$SOPS_WAIT" "return 0" "$ADD_CALL"
  v5 "v5-break-$sig" "$sig" "$SOPS_WAIT" "break" "for i in 1 2; do $ADD_CALL; done"
done
v5 v5-apply TERM apply "return 0" "$ADD_CALL"
v5 v5-upgrade TERM "$SOPS_WAIT" "return 0" \
  "provision::pomerium_upgrade always \"\$INFRA_ENVS_ROOT/fake/pomerium-routes.yaml\" sso upgrade pomerium '$REPO/charts/pomerium' -n sso"
v5 v5-upgrade-helm TERM helm "return 0" \
  "provision::pomerium_upgrade always \"\$INFRA_ENVS_ROOT/fake/pomerium-routes.yaml\" sso upgrade pomerium '$REPO/charts/pomerium' -n sso && provision::pomerium_restart sso"
# The first step of each public helper looks for the routes file; there is no staged copy yet
n=0
for call in "$ADD_CALL" \
            "provision::pomerium_routes_add_for_groups https://new.fake.example.test http://new.svc:80 fake-org:admins sso" \
            "provision::pomerium_routes_remove https://grafana.fake.example.test sso"; do
  n=$((n + 1)); c="v5-first-$n"
  setup_t "$c" secret-refs.yaml
  case_script "$c" "trap 'echo \"caller TERM\" >&2; return 0' TERM
eval \"real_\$(declare -f provision::pomerium_routes_file)\"
provision::pomerium_routes_file() { : > \"\$STUB_LOG.waiting\"; while [[ ! -e \"\$STUB_LOG.go\" ]]; do sleep 0.1; done; real_provision::pomerium_routes_file; }
if $call; then echo AFTER; else echo AFTER; fi; echo AFTER"
  signalled "$c" TERM "the first step"
  check "V5 $c, TERM in the first step: ends with 143 (got $rc), does not go on" \
    bash -c "[ $rc -eq 143 ] && ! grep -q AFTER '$WORK/$c/output.txt'"
  check "V5 $c, TERM in the first step: nothing is applied" untouched "$c"
done

# --- V6. what the messages say ------------------------------------------------------------------------------
setup_t v6 secret-refs.yaml
rc=0; STUB_HELM_FAIL_QUOTING=1 apply_routes v6 --force || rc=$?
check "V6 apply, the upgrade fails: the Secret may have changed" says v6 "sso/pomerium-config may have changed already"
check "V6 apply, the upgrade fails: does not say that nothing was applied" bash -c "! grep -qE 'nothing applied|were not applied' '$WORK/v6/output.txt'"
check "V6 apply, the upgrade fails: the kind of failure is a guess, and says so" says v6 "Likely cause, from words in the output of Helm"
fresh_log v6; rc=0; STUB_FAIL_STATUS=1 apply_routes v6 --force || rc=$?
check "V6 apply, the rollout status fails: names both causes and the command to look" \
  bash -c "grep -q '60 s ran out, or its status could not be read' '$WORK/v6/output.txt' && grep -q 'rollout status deployment/pomerium-proxy' '$WORK/v6/output.txt'"
check "V6 apply, the rollout status fails: does not report success" bash -c "! grep -q 'applied successfully' '$WORK/v6/output.txt'"
fresh_log v6; rc=0; apply_routes v6 || rc=$?
check "V6 apply, all went well: reports success" says v6 "applied successfully"

# --- V7. the note after the upgrade -------------------------------------------------------------------------
# A chart of the envs repo without the annotation: only the note after the upgrade is left for a Secret
# that Helm has just created.
setup_t v7 secret-refs.yaml
mkdir -p "$WORK/v7/envs/shared/apps"; cp -R "$REPO/charts/pomerium" "$WORK/v7/envs/shared/apps/"
sed -i.bak '/restart-pending/d' "$WORK/v7/envs/shared/apps/pomerium/templates/configsecret.yaml"
rc=0; STUB_NO_SECRET=1 STUB_FAIL_ROLLOUT=1 apply_routes v7 || rc=$?
check "V7 (Helm got the chart of the envs repo)" grep -q "^helm upgrade pomerium $WORK/v7/envs/shared" "$WORK/v7/kubectl.log"
check "V7 a chart without the annotation, a new Secret, the restart refused: fails and is owed" \
  bash -c "[ $rc -ne 0 ] && [ -e '$WORK/v7/kubectl.log.pending' ]"
fresh_log v7; rc=0; apply_routes v7 || rc=$?
check "V7 the next run restarts" restarted "$rc" v7

echo
if (( failures > 0 )); then
  echo "$failures check(s) failed (work dir kept: $WORK)"
  trap - EXIT
  exit 1
fi
echo "all checks passed"
