#!/usr/bin/env bash
# Checks tools/k3s/nexus-publisher.sh (INFRA-268) without a cluster, Nexus or GitHub: kubectl, curl (a small
# stateful Nexus REST API) and gh are stand-ins (stubs/), the environment is a fake (envs/).
#
#   1. a first run creates the selector (one clause per --path), a privilege per existing hosted repository
#      (browse/read/add/edit, no delete), the role and the user with that role only; writes the Secret file
#      (mode 600); sets the GitHub environment's secrets and variable; the probe outside the paths gets 403;
#   2. no password or admin credential reaches stdout, stderr, or the argv of curl, gh or jq, also under bash -x;
#   3. a rerun changes nothing and keeps the password, whatever characters it has; --rotate-password changes it
#      everywhere; a password that Nexus refuses, that has a line break or that is no random value stops the run,
#      and does not reach GitHub;
#   4. a lost Secret file with the user present stops before any change; a changed --path updates the selector;
#   5. --dry-run makes no change; refusals: no --path, a bad path, a built-in user, a missing explicit repo.
# Usage: tests/nexus-publisher/run.sh
# shellcheck disable=SC2016
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
REPO="$(cd "$HERE/../.." && pwd)"
# shellcheck source=tests/no-network.sh
source "$REPO/tests/no-network.sh"
SCRIPT="$REPO/tools/k3s/nexus-publisher.sh"
WORK=$(mktemp -d); trap 'rm -rf "$WORK"' EXIT
export PATH="$HERE/stubs:$PATH" STUB_ADMIN_PASS="adm1n-Secret-Value"
# jq logs its arguments and runs the real one.
mkdir "$WORK/bin"; printf '#!/bin/bash\nprintf "%%s\\n" "$*" >>"$STUB_LOG.jq"\nexec %q "$@"\n' "$(command -v jq)" >"$WORK/bin/jq"
chmod +x "$WORK/bin/jq"; export PATH="$WORK/bin:$PATH"
fails=0
check() { local name=$1; shift; if "$@" >/dev/null 2>&1; then echo "ok    $name"; else echo "FAIL  $name"; fails=$((fails+1)); fi; }

fresh() { # fresh <name>: an empty Nexus with maven-releases, maven-snapshots (hosted), npm-private, a proxy
  export STUB_STATE="$WORK/$1" STUB_LOG="$WORK/$1.log" ENVS="$WORK/$1-envs"
  mkdir -p "$STUB_STATE" "$ENVS"; cp -R "$HERE/envs/fake" "$ENVS/fake"; : >"$STUB_LOG"
  cat >"$STUB_STATE/repositories.json" <<'J'
[{"name":"maven-releases","format":"maven2","type":"hosted"},{"name":"maven-snapshots","format":"maven2","type":"hosted"},
 {"name":"npm-private","format":"npm","type":"hosted"},{"name":"maven-central","format":"maven2","type":"proxy"}]
J
}
run() { # run <tag> args...: output in $WORK/<tag>.out (stdout+stderr), exit code in $WORK/<tag>.rc
  local tag=$1 rc=0; shift
  INFRA_ENVS_ROOT="$ENVS" bash ${TRACE:+-x} "$SCRIPT" fake "$@" >"$WORK/$tag.out" 2>&1 </dev/null || rc=$?
  echo "$rc" >"$WORK/$tag.rc"
}
rc() { cat "$WORK/$1.rc"; }
pw() { cat "$STUB_STATE/passwords/teob-cc-publish"; }
SECRET() { echo "$ENVS/fake/secrets.plain/nexus-publisher-teob-cc-publish.secret.yaml"; }
writes() { grep -c -E '^(POST|PUT) /service' "$STUB_LOG.http" || true; }

ARGS=(teob-cc-publish --path cc/teob --path @teob --github teob-cc/kafka-journal-pekko --github teob-cc/teob)

# --- 1. first run -----------------------------------------------------------------------------------------
fresh first; run first "${ARGS[@]}"
check "first: exits 0" test "$(rc first)" = 0
check "first: selector with one clause per --path" \
  bash -c '[[ "$(jq -r .expression "$1")" == "path =^ \"/cc/teob/\" or path =^ \"/@teob/\"" ]]' _ "$STUB_STATE/selectors/teob-cc-publish-paths.json"
check "first: a privilege per hosted repository, none for the proxy" \
  bash -c '[[ "$(ls "$1" | sort | tr "\n" " ")" == "teob-cc-publish-maven-releases.json teob-cc-publish-maven-snapshots.json teob-cc-publish-npm-private.json " ]]' _ "$STUB_STATE/privileges"
check "first: privileges browse/read/add/edit, no delete, format of the repository" \
  bash -c '[[ "$(jq -c "[.actions,.format]" "$1/teob-cc-publish-npm-private.json")" == "[[\"BROWSE\",\"READ\",\"ADD\",\"EDIT\"],\"npm\"]" ]]' _ "$STUB_STATE/privileges"
check "first: the role holds exactly the three privileges" \
  bash -c '[[ "$(jq -c .privileges "$1")" == "[\"teob-cc-publish-maven-releases\",\"teob-cc-publish-maven-snapshots\",\"teob-cc-publish-npm-private\"]" ]]' _ "$STUB_STATE/roles/teob-cc-publish.json"
check "first: the user has that role only" bash -c '[[ "$(jq -c .roles "$1")" == "[\"teob-cc-publish\"]" ]]' _ "$STUB_STATE/users/teob-cc-publish.json"
check "first: the Secret file holds the user's password, mode 600" \
  bash -c '[[ "$(yq -r .stringData.password "$1")" == "$2" && "$(stat -c %a "$1" 2>/dev/null || stat -f %Lp "$1")" == 600 ]]' _ "$(SECRET)" "$(pw)"
check "first: password is long" bash -c '(( ${#1} >= 30 ))' _ "$(pw)"
check "first: both GitHub environments got the user and password" \
  bash -c 'for r in kafka-journal-pekko teob; do [[ "$(cat "$1/teob-cc/$r/nexus/NEXUS_USERNAME")" == teob-cc-publish && "$(cat "$1/teob-cc/$r/nexus/NEXUS_PASSWORD")" == "$2" ]] || exit 1; done' _ "$STUB_STATE/gh-secrets" "$(pw)"
check "first: NEXUS_REGISTRY variable is nexus-api.<HOSTNAME>" grep -q -- "gh variable set NEXUS_REGISTRY --env nexus -R teob-cc/teob --body nexus-api.fake.example.com" "$STUB_LOG"
check "first: the probe outside the paths was refused (403)" grep -q "refused outside its paths" "$WORK/first.out"
check "first: an upload inside the paths would be accepted" \
  bash -c 'printf "user = \"teob-cc-publish:%s\"\n" "$1" >"$2/cfg"; [[ "$(curl -s -o /dev/null -w "%{http_code}" -X PUT -K "$2/cfg" https://nexus-api.fake.example.com/repository/maven-releases/cc/teob/x/1/x-1.pom)" == 201 ]]' _ "$(pw)" "$WORK"

# --- 2. secrets stay out of output and argv ---------------------------------------------------------------
fresh traced; TRACE=1 run traced "${ARGS[@]}"
for t in first traced; do
  check "$t: no password or admin credential in the output" \
    bash -c '! grep -q -F -e "$1" -e "$2" "$3"' _ "$(cat "$WORK/$t/passwords/teob-cc-publish")" "$STUB_ADMIN_PASS" "$WORK/$t.out"
  check "$t: none on gh's argv" bash -c '! grep -q -F -e "$1" -e "$2" "$3"' _ "$(cat "$WORK/$t/passwords/teob-cc-publish")" "$STUB_ADMIN_PASS" "$WORK/$t.log"
  check "$t: none on jq's argv, which was logged" bash -c 'grep -q -F teob-cc-publish "$3" && ! grep -q -F -e "$1" -e "$2" "$3"' _ "$(cat "$WORK/$t/passwords/teob-cc-publish")" "$STUB_ADMIN_PASS" "$WORK/$t.log.jq"
  check "$t: credentials never on curl's argv (-u) and bodies only on stdin" bash -c '[[ ! -e "$1/argv-leak" && ! -e "$1/argv-data" ]]' _ "$WORK/$t"
done
check "traced: exits 0 under bash -x" test "$(rc traced)" = 0

# --- 3. rerun, rotate -------------------------------------------------------------------------------------
STUB_STATE="$WORK/first" STUB_LOG="$WORK/first.log" ENVS="$WORK/first-envs"
before=$(pw); : >"$STUB_LOG.http"; run rerun "${ARGS[@]}"
check "rerun: exits 0" test "$(rc rerun)" = 0
check "rerun: no Nexus write" test "$(writes)" = 0
check "rerun: the password is kept" test "$(pw)" = "$before"
: >"$STUB_LOG.http"; run rotate "${ARGS[@]}" --rotate-password
check "rotate: exits 0" test "$(rc rotate)" = 0
check "rotate: one write, the password change" bash -c '[[ "$(grep -E "^(POST|PUT) /service" "$1")" == "PUT /service/rest/v1/security/users/teob-cc-publish/change-password admin" ]]' _ "$STUB_LOG.http"
check "rotate: Nexus, the file and GitHub have the new password" \
  bash -c '[[ "$1" != "$2" && "$(yq -r .stringData.password "$3")" == "$1" && "$(cat "$4")" == "$1" ]]' _ "$(pw)" "$before" "$(SECRET)" "$STUB_STATE/gh-secrets/teob-cc/teob/nexus/NEXUS_PASSWORD"

# A password that the operator put in the file stays the same value, in YAML, in Nexus's login and in GitHub.
kept() { # kept <tag> <password>
  printf '%s' "$2" >"$STUB_STATE/passwords/teob-cc-publish"
  VALUE=$2 yq -i '.stringData.password = strenv(VALUE)' "$(SECRET)"
  run "$1" "${ARGS[@]}"
  check "$1: exits 0" test "$(rc "$1")" = 0
  check "$1: the file has the same value, a string" \
    bash -c '[[ "$(yq -o=json .stringData.password "$1")" == "$(printf %s "$2" | jq -Rs .)" ]]' _ "$(SECRET)" "$2"
  check "$1: GitHub has it" bash -c '[[ "$(cat "$1"; echo .)" == "$2." ]]' _ "$STUB_STATE/gh-secrets/teob-cc/teob/nexus/NEXUS_PASSWORD" "$2"
}
i=0
for v in 012345678901234567890123456789 true 'a #b: c' ' blanks ' "q\"uo'te\\\\x"; do i=$((i+1)); kept "kept-$i" "$v"; done

# What cannot be right stops the run before anything is written, and never reaches GitHub.
stopped() { # stopped <tag> <text>: it failed with this text, and GitHub has what it had
  check "$1: fails" test "$(rc "$1")" != 0
  check "$1: says why" grep -qF -- "$2" "$WORK/$1.out"
  check "$1: GitHub was not asked" bash -c '! grep -q "^gh " "$1"' _ "$STUB_LOG"
}
file_pw() { VALUE=$1 yq -i '.stringData.password = strenv(VALUE)' "$(SECRET)"; }
good=$(pw)
file_pw not-the-password; : >"$STUB_LOG"; run wrong "${ARGS[@]}"
stopped wrong "does not accept the user with this password (401)"
file_pw "$good"$'\n'; : >"$STUB_LOG"; : >"$STUB_LOG.http"; run linebreak teob-cc-publish --path cc/other --github teob-cc/teob
stopped linebreak "has a line break"
check "linebreak: no Nexus write" test "$(writes)" = 0
file_pw "$good"; cp "$(SECRET)" "$WORK/good.yaml"
printf 'stringData: {password: "x\n' >"$(SECRET)"; : >"$STUB_LOG"; : >"$STUB_LOG.http"; run unreadable "${ARGS[@]}"
stopped unreadable "cannot read the password"
check "unreadable: no Nexus write" test "$(writes)" = 0
cp "$WORK/good.yaml" "$(SECRET)"
printf '#!/bin/bash\n[[ "$1" != rand ]] || { printf "%%s" "$STUB_RAND"; exit; }\nexec %q "$@"\n' "$(command -v openssl)" >"$WORK/bin/openssl"; chmod +x "$WORK/bin/openssl"
for r in "" cut/Off; do
  t="random-${#r}"; : >"$STUB_LOG"; : >"$STUB_LOG.http"; STUB_RAND=$r run "$t" "${ARGS[@]}" --rotate-password
  stopped "$t" "openssl rand gave no usable random value"
  check "$t: no Nexus write" test "$(writes)" = 0
  check "$t: the password is the old one" test "$(pw)" = "$good"
done
# Random values of only "/" and "+": nothing is left of them. It takes another one, or stops.
printf '#!/bin/bash\n[[ "$1" != rand || ! -s %q ]] || { sed -i.bak 1d %q; printf "/+/+/+/+/+%%.0s" 1 2 3 4; exit; }\nexec %q "$@"\n' "$WORK/thin" "$WORK/thin" "$(PATH=${PATH#"$WORK/bin:"} command -v openssl)" >"$WORK/bin/openssl"
for n in 99 2; do
  printf "%${n}s" "" | tr " " "\n" >"$WORK/thin"; : >"$STUB_LOG"; : >"$STUB_LOG.http"; run "thin-$n" "${ARGS[@]}" --rotate-password
  [[ $n == 99 ]] || break
  stopped thin-99 "characters after 5 tries"
  check "thin-99: no Nexus write" test "$(writes)" = 0
  check "thin-99: the password is the old one" test "$(pw)" = "$good"
done
check "thin-2: ends well" test "$(rc thin-2)" = 0
check "thin-2: the password is new and long enough" bash -c '[[ ${#1} -ge 30 && $1 != "$2" ]]' _ "$(pw)" "$good"
rm "$WORK/bin/openssl"

# A refused request: of one with a password only the code is shown, for the answer can repeat it.
refused() { # refused <tag> <request> args...
  local t=$1 STUB_REFUSE=$2 x; shift 2; export STUB_REFUSE
  for x in "" 1; do
    : >"$STUB_LOG"; : >"$STUB_LOG.bodies"; TRACE=$x run "$t" "${ARGS[@]}" "$@"
    sent=$(tail -n 1 "$STUB_LOG.bodies"); [[ $sent != '{'* ]] || sent=$(jq -r .password <<<"$sent")
    check "$t${x:+-x}: fails, with the HTTP code" bash -c '[[ "$1" != 0 ]] && grep -q "HTTP 400" "$2"' _ "$(rc "$t")" "$WORK/$t.out"
    check "$t${x:+-x}: the password is not in the output" bash -c '[[ ${#1} -ge 30 ]] && ! grep -qF -- "$1" "$2"' _ "$sent" "$WORK/$t.out"
  done
  unset STUB_REFUSE
}
refused refused-change /change-password --rotate-password
check "refused-change: the new password is in no file, and the run says what to do" grep -qF "run again with --rotate-password" "$WORK/refused-change.out"
OLD_STATE=$STUB_STATE; export STUB_STATE="$WORK/refused-state"; mkdir -p "$STUB_STATE"; cp "$OLD_STATE/repositories.json" "$STUB_STATE/"
refused refused-create "POST /v1/security/users"
check "refused-create: the password is in the file, so nothing is said about a new one" bash -c '! grep -q rotate-password "$1"' _ "$WORK/refused-create.out"
rm -rf "$STUB_STATE/selectors"
STUB_REFUSE="POST /v1/security/content-selectors" STUB_SAYS='[{"id":"name","message":"a bad name","token":"not-for-a-log"}]' run refused-other "${ARGS[@]}"
check "refused-other: what Nexus says is shown, without a credential" \
  bash -c 'grep -q "HTTP 400 .*a bad name" "$1" && ! grep -q not-for-a-log "$1"' _ "$WORK/refused-other.out"
export STUB_STATE=$OLD_STATE

# --- 4. lost file, changed paths --------------------------------------------------------------------------
mv "$(SECRET)" "$WORK/kept.yaml"; : >"$STUB_LOG.http"; run lost "${ARGS[@]}"
check "lost file: refused" bash -c '[[ "$1" != 0 ]] && grep -q "decrypt the sops copy" "$2"' _ "$(rc lost)" "$WORK/lost.out"
check "lost file: no Nexus write" test "$(writes)" = 0
mv "$WORK/kept.yaml" "$(SECRET)"
: >"$STUB_LOG.http"; run paths teob-cc-publish --path cc/teob
check "paths: the selector is updated, nothing else" \
  bash -c '[[ "$(grep -E "^(POST|PUT) /service" "$1")" == "PUT /service/rest/v1/security/content-selectors/teob-cc-publish-paths admin" ]]' _ "$STUB_LOG.http"

# --- 5. dry run, refusals ---------------------------------------------------------------------------------
fresh dry; run dry "${ARGS[@]}" --dry-run
check "dry run: exits 0, no Nexus write, no file, no gh write" \
  bash -c '[[ "$1" == 0 && "$(grep -c -E "^(POST|PUT) /service" "$2.http" || true)" == 0 && ! -e "$3" ]] && ! grep -q "^gh " "$2"' _ "$(rc dry)" "$STUB_LOG" "$ENVS/fake/secrets.plain/nexus-publisher-teob-cc-publish.secret.yaml"
check "dry run: shows the user create without its password" bash -c 'grep -q "(dry run) POST /v1/security/users <password>" "$1"' _ "$WORK/dry.out"
fresh refuse
run nopath teob-cc-publish;                        check "refused: no --path" test "$(rc nopath)" != 0
run badpath teob-cc-publish --path '../x';         check "refused: a path with .." test "$(rc badpath)" != 0
run builtin admin --path cc/teob;                  check "refused: the admin user" test "$(rc builtin)" != 0
run norepo teob-cc-publish --path cc/teob --repo missing; check "refused: a missing explicit repository" test "$(rc norepo)" != 0
run proxy teob-cc-publish --path cc/teob --repo maven-central; check "refused: a proxy repository" test "$(rc proxy)" != 0
STUB_NO_ADMIN=1 run noadmin teob-cc-publish --path cc/teob; check "refused: no admin Secret" test "$(rc noadmin)" != 0
check "refusals: no Nexus write" test "$(writes)" = 0

if (( fails > 0 )); then echo "$fails check(s) failed"; exit 1; fi
echo "all checks passed"
