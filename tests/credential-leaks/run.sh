#!/usr/bin/env bash
# No credential in the arguments of a process (here or in a container), in a `bash -x` trace, in the output
# or in an error message (INFRA-315), for the scripts that have no suite of their own for it. The real
# scripts and functions run with stand-ins (stubs/) for every tool that gets a credential or could show one.
# Every secret value starts with LEAK, and holds quotes, backslashes, $, spaces and non-ASCII characters
# where its format allows them. Each case runs twice, plain and with `bash -x`, and must
#   1. end well;
#   2. have no secret, plain or base64, in a logged argument list or in the output with the trace;
#   3. still give the receiver (server, Secret, GitHub, container) exactly the right value.
#
#   a. what the stand-in reads from a curl config is what the real curl reads from it
#   b. whole scripts: validate-keys, preflight-cluster, registry-credentials, provision-org-secrets,
#      setup-gh-runner, get-github-token, postgres-dump
#   c. parts of scripts: architecture-doc, the two Hetzner scripts, provision-gpu-host, nexus, amneziawg,
#      scylla, mysql, postgres
#   d. failures: what is shown, and that the run stops
# Usage: tests/credential-leaks/run.sh
# shellcheck disable=SC2016,SC2034,SC2089,SC2090
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
REPO="$(cd "$HERE/../.." && pwd)"
WORK=$(mktemp -d); trap 'rm -rf "$WORK"' EXIT
fails=0
check() { local name=$1; shift; if "$@" >/dev/null 2>&1; then echo "ok    $name"; else echo "FAIL  $name"; fails=$((fails+1)); fi; }

# --- Stand-ins and the fake environment -------------------------------------------------------------------
export REAL_PATH=$PATH
# shellcheck source=tests/no-network.sh
source "$REPO/tests/no-network.sh"
mkdir -p "$WORK/bin" "$WORK/home/.ssh"
cp "$HERE"/stubs/* "$WORK/bin/"
for t in jq yq openssl xargs sed awk grep tr base64 head tail cut cat tee env; do cp "$HERE/stubs/logged" "$WORK/bin/$t"; done
for t in nc dig; do printf '#!/bin/sh\nexit 0\n' >"$WORK/bin/$t"; done
printf '#!/bin/sh\nexit 0\n' >"$WORK/bin/sleep"; chmod +x "$WORK"/bin/*
export HOME="$WORK/home"; : >"$HOME/.ssh/id_ed25519"; : >"$HOME/.ssh/id_ed25519.pub"
unset NEXUS_USERNAME NEXUS_PASSWORD HARBOR_USERNAME HARBOR_PASSWORD GH_TOKEN GITHUB_TOKEN ENV_NAME 2>/dev/null || true

ODD='"q\b\\ $HOME `id` '\''s'\'' é%s'   # what a careless quoting changes
ROBOT_PW="LEAKrobot$ODD" CF="LEAKcf-Tok_1+/x=" TS="tskey-api-LEAKts-1"
HARBOR_PW="LEAKharbor$ODD" NEXUS_PW="LEAKnexus$ODD" ADMIN_PW="LEAKadmin$ODD" PG_PW="LEAKpg$ODD" MY_PW="LEAKmy$ODD"
CQL_PW="LEAKcql$ODD"
export STUB_INSTALL_TOKEN="ghs_LEAKinst$ODD" STUB_REG_TOKEN='LEAKreg-Tok$x' STUB_RESCUE_PASSWORD="LEAKrescue$ODD"
export STUB_ROBOT_SECRET="LEAKhr$ODD" STUB_AUTHKEY='tskey-auth-LEAKkey-1' STUB_RAND='LEAKrand/Gen+1='
openssl genrsa -out "$WORK/key.pem" 2048 2>/dev/null; openssl rsa -in "$WORK/key.pem" -pubout -out "$WORK/key.pub" 2>/dev/null

ENVS="$WORK/repo/envs"; SHARED="$ENVS/shared/secrets.plain"; FAKE="$ENVS/fake"
mkdir -p "$SHARED" "$FAKE/secrets.plain" "$FAKE/gpu-worker"
git init -q "$WORK/repo"; echo 'secrets.plain/' >"$WORK/repo/.gitignore"
printf 'HOSTNAME=fake.example.com\nEXTERNAL_IP=192.0.2.10\nVLAN_IP=198.51.100.1/24\nACME_EMAIL=ops@example.com\nHARBOR_ADMIN_PASSWORD="LEAKenv pw"\n' >"$FAKE/env.properties"
printf 'HOSTNAME=gpu.example.com\nEXTERNAL_IP=192.0.2.11\nVLAN_IP=198.51.100.2/24\nAPI_KEY="LEAKenv pw"\n' >"$FAKE/gpu-worker/env.properties"
mkdir -p "$FAKE/scopes/s1"; printf 'NODES=3\nAPI_KEY="LEAKenv pw"\n' >"$FAKE/scopes/s1/scope.properties"
printf 'creation_rules:\n  - age: age1fake\n' >"$WORK/repo/.sops.yaml"
printf '%s\n%s\n' '#ws+fake' "$ROBOT_PW" >"$SHARED/hetzner-webservice-user.txt"
printf 'stringData:\n  api-token: "%s"\n' "$CF" >"$SHARED/cloudflare.yaml"
printf '%s\n' "$TS" >"$SHARED/tailscale-api-key.txt"
{ printf 'stringData:\n  githubAppID: "123"\n  githubAppInstallationID: "456"\n  githubAppPrivateKey: |\n'; sed 's/^/    /' "$WORK/key.pem"; } \
  >"$SHARED/github-app-credentials.yaml"
printf 'stringData:\n  githubOrg: fake-org\n  githubClientID: fake-id\n  githubClientSecret: LEAKoauth\n' >"$FAKE/secrets.plain/github-oauth-credentials.yaml"

secret() { mkdir -p "$STUB_STATE/secrets/$1/$2"; printf '%s' "$4" >"$STUB_STATE/secrets/$1/$2/$3"; } # <ns> <name> <key> <value>
seed() { # the Secrets of the fake cluster
  secret harbor harbor-robot-runner username 'robot$runner'; secret harbor harbor-robot-runner password "$HARBOR_PW"
  secret nexus nexus-deployment-credentials username deployment; secret nexus nexus-deployment-credentials password "$NEXUS_PW"
  secret nexus nexus-admin-credentials username admin; secret nexus nexus-admin-credentials password "$ADMIN_PW"
  secret postgres postgres-cluster-superuser username postgres; secret postgres postgres-cluster-superuser password "$PG_PW"
  secret postgres postgres-cluster-app username app; secret postgres postgres-cluster-app password "$PG_PW"
  secret mysql mysql-cluster-secrets root "$MY_PW"
}

# --- Running and checking ---------------------------------------------------------------------------------
run() { # run <tag> <command...>: output in $WORK/<tag>.out (stdout alone in .stdout), exit code in .rc
  local tag=$1 rc=0; shift
  export STUB_STATE="$WORK/$tag.state" STUB_LOG="$WORK/$tag.args"
  rm -rf "$STUB_STATE"; mkdir -p "$STUB_STATE"; : >"$STUB_LOG"; : >"$STUB_STATE/http"; seed
  ${BEFORE:-:}
  (cd "$WORK" && INFRA_ENVS_ROOT="$ENVS" PATH="$WORK/bin:$PATH" "$@" >"$WORK/$tag.stdout" 2>"$WORK/$tag.stderr" </dev/null) || rc=$?
  cat "$WORK/$tag.stdout" "$WORK/$tag.stderr" >"$WORK/$tag.out"; echo "$rc" >"$WORK/$tag.rc"
}
# True when has-secret.py read the file and found nothing: its exit code 2 is an error of its own.
no_secret() { local rc=0; python3 -I "$HERE/has-secret.py" "$1" || rc=$?; [[ $rc == 1 && -f $1 ]]; }
rc_is() { [[ "$(cat "$WORK/$1.rc")" == "$2" ]]; }
has_trace() { grep -qE '^[+]+ [^[:space:]]' "$1"; }   # PS4 is "+ ", its first character repeated per level
has() { [[ "$(cat "$1")" == *"$2"* ]]; }
hasnt() { [[ -n "$2" && "$(cat "$1")" != *"$2"* ]]; }
got() { [[ -f "$1" && "$(cat "$1"; echo .)" == "$2." ]]; }           # got <file> <exact content>
# sent <tag> <method> <url part> <login> [<body>]: the server got a request like this
sent() { WANT_LOGIN=$4 WANT_BODY=${5:-} awk -F'\t' -v m="$2" -v u="$3" '
  $1 == m && index($2, u) && $3 == ENVIRON["WANT_LOGIN"] && (ENVIRON["WANT_BODY"] == "" || $4 == ENVIRON["WANT_BODY"]) { f = 1 }
  END { exit !f }' "$WORK/$1.state/http"; }
both() { # both <tag> <command, bash first...>: plain as <tag>, traced as <tag>-x, with checks 1 and 2
  local tag=$1 t; shift 2
  run "$tag" bash "$@"; run "$tag-x" bash -x "$@"
  for t in "$tag" "$tag-x"; do
    check "$t: ends well" rc_is "$t" 0
    check "$t: no secret in an argument" no_secret "$WORK/$t.args"
    check "$t: no secret in the output" no_secret "$WORK/$t.out"
  done
  check "$tag-x: has a trace" has_trace "$WORK/$tag-x.stderr"
}
each() { # each <tag> <check name> <function> <args...>: the function gets the tag first, for both runs
  local tag=$1 name=$2 f=$3 t; shift 3
  for t in "$tag" "$tag-x"; do check "$t: $name" "$f" "$t" "$@"; done
}
state_got() { got "$WORK/$1.state/$2" "$3"; }
out_has() { has "$WORK/$1.out" "$2"; }
out_hasnt() { hasnt "$WORK/$1.out" "$2"; }
args_have() { has "$WORK/$1.args" "$2"; }
traced() { grep -qF -- "$2" <(grep -E '^[+]+ ' "$WORK/$1.stderr"); }   # traced <tag> <text of a command>
args_havent() { hasnt "$WORK/$1.args" "$2"; }

# Parts of a script: fn prints the functions of these names, with the one behind a wrapper that turns the
# trace off (_name, name__impl); a name the script does not have is left out.
fn() { # fn <file> <name...>
  local file=$1 n v; shift
  for n in "$@"; do
    for v in "$n" "_$n" "${n}__impl"; do
      awk -v n="$v" '!on && (index($0, n "() {") == 1 || index($0, n "(){") == 1 || index($0, "function " n "(){") == 1) { on = 1
          if ($0 ~ /}[[:space:]]*(#.*)?$/) { print; exit } }
        held != "" { print held; held = ""; if ($0 !~ /^[A-Z]+$/) exit }   # } at the end of a here-document goes on
        on && /^}/ { held = $0; next } on { print } END { if (held != "") print held }' "$file"
    done
  done
}
piece() { # piece <name>: a script from stdin, behind the shared functions and plain log helpers
  { echo 'set -euo pipefail'; printf 'source %q\n' "$REPO/tools/provision-common.sh"
    echo 'for f in log info warn err ok dbg plan; do eval "$f() { echo \"[$f] \$*\" >&2; }"; done'
    echo 'ENV_NAME=fake HOSTNAME=fake.example.com EXTERNAL_IP=192.0.2.10 DEBUG=${DEBUG:-false} DRY_RUN=false'
    echo 'RED="" GREEN="" YELLOW="" BLUE="" NC="" ENVS_ROOT=$(provision::envs_root) ENV_ROOT=$ENVS_ROOT'
    cat; } >"$WORK/$1.sh"
}
T="$REPO/tools"

# --- 0. the checks themselves ---------------------------------------------------------------------------------
finds() { ! no_secret "$WORK/sample" && [[ -s $WORK/sample ]]; }
i=0
for before in '' u us use; do for after in '' w wx; do i=$((i+1))
  printf '%sLEAKpw%s' "$before" "$after" | base64 >"$WORK/sample"
  check "no_secret: finds the marker in base64 after ${#before} and before ${#after} characters" finds
done; done
printf '%070dLEAKpw%070d' 0 0 | openssl base64 >"$WORK/sample"; check "no_secret: finds it in base64 over several lines" finds
printf '{"auths":{"r":{"auth":"%s"}}}' "$(printf 'robot:LEAKpw' | base64)" | base64 | tr -d '\n' >"$WORK/sample"
check "no_secret: finds it in base64 in base64" finds
printf 'auth=%s' "$(printf '??>LEAKpw??>' | base64 | tr '+/' '-_')" >"$WORK/sample"; check "no_secret: finds it in the URL alphabet" finds
printf '+ kubectl get pods --namespace nexus\nTEVB RUFL xFQU\n' >"$WORK/sample"
check "no_secret: finds nothing in text without it" no_secret "$WORK/sample"
not() { ! "$@"; }
check "no_secret: a file that is not there is no proof" not no_secret "$WORK/none"
printf ' a line with a blank in front\n- a list\n+1 a number\n' >"$WORK/sample"
check "has_trace: text with a blank in front is no trace" not has_trace "$WORK/sample"
bash -xc 'x=$(echo y)' 2>"$WORK/sample"; check "has_trace: a trace is one" has_trace "$WORK/sample"

# --- a. the stand-in for curl reads a config as curl does ---------------------------------------------------
run config bash -c "source '$T/provision-common.sh'; provision::curl_user_cfg '#ws+fake' \"\$1\" >'$WORK/user.cfg'; provision::curl_auth_cfg Bearer \"\$1\" >'$WORK/auth.cfg'
  curl -K '$WORK/user.cfg' https://a.example.com/; curl -K '$WORK/auth.cfg' https://a.example.com/" _ "$ROBOT_PW"
check "config: the stand-in reads the login" sent config GET a.example.com "#ws+fake:$ROBOT_PW"
check "config: the stand-in reads the header" sent config GET a.example.com "Bearer $ROBOT_PW"
# The real curl, without a network: --libcurl writes the options it took from the config as C source.
c_text() { python3 -c 'import re,sys
t=sys.stdin.buffer.read()
t=re.sub(rb"\\([0-7]{3}|x[0-9a-fA-F]{2}|.)", lambda m: bytes([int(m[1],8)]) if len(m[1])==3 and m[1][:1]!=b"x" else bytes([int(m[1][1:],16)]) if m[1][:1]==b"x" else m[1], t)
sys.stdout.buffer.write(t)'; }
curl -s -K "$WORK/user.cfg" -K "$WORK/auth.cfg" --libcurl "$WORK/real.c" file:///dev/null || true
c_text <"$WORK/real.c" >"$WORK/real.txt"
check "config: the real curl reads the same login" has "$WORK/real.txt" "\"#ws+fake:$ROBOT_PW\""
check "config: the real curl reads the same header" has "$WORK/real.txt" "\"Authorization: Bearer $ROBOT_PW\""

# --- a2. files with credentials, read with the trace on -----------------------------------------------------------
# A private age key in the environment, where the shared functions and the sops scripts look for one, and in a file.
AGE_KEY=AGE-SECRET-KEY-1LEAKAGE
printf '# a key\n%s\n' "$AGE_KEY" >"$WORK/age.txt"
printf '#!/bin/sh\n[ "$(cat "$2")" = "$AGE_KEY" ] && echo age1fakepublic\n' >"$WORK/bin/age-keygen"
printf '#!/bin/sh\necho decrypted\n' >"$WORK/bin/sops"; chmod +x "$WORK"/bin/*
echo 'provision::age_list_public_recipients "$1"; : "the trace is back"' | piece age
export AGE_KEY SOPS_AGE_KEY=$AGE_KEY
both age bash "$WORK/age.sh" "$WORK/age.txt"
each age "the public key is printed" out_has age1fakepublic
check "age-x: the trace comes back" traced age-x 'the trace is back'
mkdir -p "$FAKE/secrets.sops"; : >"$FAKE/secrets.sops/kubeconfig"; : >"$FAKE/secrets.sops/s.yaml"
printf 'secrets.plain/\nkubeconfig.yaml\n' >"$WORK/repo/.gitignore"
both sops-kubeconfig bash "$T/sops/kubeconfig.sh" restore fake --force
both sops-decrypt bash "$T/sops/decrypt.sh" fake s.yaml "$WORK/decrypted"
rm -rf "$FAKE/secrets.sops" "$FAKE/kubeconfig.yaml"; rm "$WORK/bin/sops"
unset AGE_KEY SOPS_AGE_KEY

# env.properties can hold credentials. Its variables are global, also when a function reads it.
is_global='echo "value: ${HARBOR_ADMIN_PASSWORD:+set} ${API_KEY:+set}"; : "the trace is back"'
echo 'f() { provision::load_env fake; provision::load_scope fake s1; }; f; '"$is_global" | piece load-env
both load-env bash "$WORK/load-env.sh"
each load-env "the variables are global" out_has "value: set set"
check "load-env-x: the trace comes back" traced load-env-x 'the trace is back'
for f in provision-gpu-host provision-hetzner-baremetal provision-hetzner-cloud k3s/setup-gpu-controld k3s/join-worker \
  k3s/gpu-local k3s/setup-gh-runner k3s/gpu-nvidia; do
  t="env-${f##*/}"
  { echo 'ENV_FILE=$ENVS_ROOT/fake/gpu-worker/env.properties; SCOPE_NODE_ENV_SOURCE=$ENV_FILE'
    # The lines that read the file, with the ones right before and after that switch the trace.
    grep -E -B2 -A1 '^ *source "\$\{?(ENV_FILE|SCOPE_NODE_ENV_SOURCE)\}?"' "$T/$f.sh" | grep -E '^ *(source|provision::xtrace_)'
    echo "$is_global"; } | piece "$t"
  both "$t" bash "$WORK/$t.sh"
  each "$t" "the variables are global" out_has "value:  set"
  check "$t-x: the trace comes back" traced "$t-x" 'the trace is back'
done
{ grep '^prop() ' "$T/migrate-apps.sh"; echo 'echo "ip: $(prop "$ENVS_ROOT" fake EXTERNAL_IP)"'; } | piece migrate
both migrate bash "$WORK/migrate.sh"
each migrate "the property is read" out_has "ip: 192.0.2.10"

# --- b. whole scripts ---------------------------------------------------------------------------------------
mkdir -p "$HOME/.config/sops/age"; : >"$HOME/.config/sops/age/keys.txt"
jwt_ok() { # the JWT that GitHub got for the installation token is signed with the App's key
  local jwt s
  jwt=$(awk -F'\t' 'index($2, "/access_tokens") { sub(/^Bearer /, "", $3); print $3; exit }' "$WORK/$1.state/http")
  s=$(printf '%s' "${jwt##*.}" | tr -- '-_' '+/'); while (( ${#s} % 4 )); do s+="="; done
  printf '%s' "$s" | openssl base64 -d -A >"$WORK/sig"
  printf '%s' "${jwt%.*}" | openssl dgst -sha256 -verify "$WORK/key.pub" -signature "$WORK/sig"
}

both validate bash "$T/validate-keys.sh" fake
each validate "Robot gets the login" sent GET robot-ws "#ws+fake:$ROBOT_PW"
each validate "Tailscale gets the key" sent GET api.tailscale.com "$TS:"
each validate "Cloudflare gets the token" sent GET api.cloudflare.com "Bearer $CF"

both preflight bash "$T/preflight-cluster.sh" fake
each preflight "Tailscale gets the key" sent GET api.tailscale.com "$TS:"

both registry bash "$T/k3s/registry-credentials.sh" fake app
each registry "GitHub gets a JWT of the App" jwt_ok
each registry "gh gets the token of the installation" state_got gh/token "$STUB_INSTALL_TOKEN"
each registry "the repository gets the Harbor password" state_got gh/fake-org/app/HARBOR_PASSWORD "$HARBOR_PW"
each registry "the repository gets the Nexus password" state_got gh/fake-org/app/NEXUS_PASSWORD "$NEXUS_PW"
both setup-local bash "$T/k3s/registry-credentials.sh" --setup-local
check "setup-local: the file has the Nexus password" grep -qxF "export NEXUS_PASSWORD=$NEXUS_PW" "$HOME/nexus-env.sh"

both orgsecrets bash "$T/k3s/provision-org-secrets.sh" fake
each orgsecrets "GitHub gets a JWT of the App" jwt_ok
each orgsecrets "gh gets the token of the installation" state_got gh/token "$STUB_INSTALL_TOKEN"
each orgsecrets "the organization gets the Harbor password" state_got gh/fake-org/HARBOR_PASSWORD_FAKE "$HARBOR_PW"
each orgsecrets "the organization gets the Nexus password" state_got gh/fake-org/NEXUS_PASSWORD_FAKE "$NEXUS_PW"
each orgsecrets "the repository's environment gets the Harbor password" state_got gh/fake-org/app/HARBOR_PASSWORD "$HARBOR_PW"
each orgsecrets "the repository's environment gets the Nexus password" state_got gh/fake-org/app/NEXUS_PASSWORD "$NEXUS_PW"

both runner bash "$T/k3s/setup-gh-runner.sh" fake gpu-worker --repo fake-org/app --ssh-user admin
each runner "GitHub gets a JWT of the App" jwt_ok
each runner "GitHub gets the token of the installation" sent POST registration-token "Bearer $STUB_INSTALL_TOKEN"
state_has() { has "$WORK/$1.state/$2" "$3"; }
each runner "the server gets the registration token, on stdin" state_has ssh.stdin "--token '$STUB_REG_TOKEN'"

# This one prints the token, on stdout and nowhere else. It turns the trace off in its first lines.
for t in token token-x; do
  x=""; [[ $t == token ]] || x=-x
  run "$t" env GITHUB_APP_ID=123 GITHUB_APP_INSTALLATION_ID=456 GITHUB_APP_PRIVATE_KEY_FILE="$WORK/key.pem" bash $x "$T/debug/get-github-token.sh"
  check "$t: ends well" rc_is "$t" 0
  check "$t: GitHub gets a JWT of the App" jwt_ok "$t"
  check "$t: prints the token" got "$WORK/$t.stdout" "$STUB_INSTALL_TOKEN"$'\n'
  check "$t: no secret in an argument" no_secret "$WORK/$t.args"
  check "$t: no secret on stderr" no_secret "$WORK/$t.stderr"
done

export STUB_EXEC_OUT=1
both pgdump bash "$T/k3s/postgres-dump.sh" app --env fake --output "$WORK/app.sql"
unset STUB_EXEC_OUT
each pgdump "pg_dump runs as the superuser" args_have "pg_dump -U postgres"

# --- c. parts of scripts --------------------------------------------------------------------------------------
{ sed -n '/^# Hetzner Robot record/,/|| ROBOT_LINE="\${HCLOUD/p' "$T/architecture-doc.sh"; echo 'echo "line: $ROBOT_LINE"'; } | piece archdoc
both archdoc bash "$WORK/archdoc.sh"
each archdoc "Robot gets the login" sent GET robot-ws "#ws+fake:$ROBOT_PW"
each archdoc "the answer is in the line" out_has 'line: Hetzner bare-metal **AX41**, datacenter **FSN1**'

B="$T/provision-hetzner-baremetal.sh" C="$T/provision-hetzner-cloud.sh"
{ fn "$B" robot::read_credentials robot::api robot::rescue_active
  echo 'DEBUG=true; robot::read_credentials; robot::api GET "/server/$EXTERNAL_IP" >/dev/null; robot::rescue_active && echo "rescue: active"
    robot::api GET "/server/$EXTERNAL_IP/boot/rescue" | jq -r "\"ip: \" + .rescue.server_ip"
    rc=0; STUB_CODE=401 STUB_ANSWER="{\"error\":{\"code\":\"UNAUTHORIZED\"}}" robot::api GET /server >/dev/null || rc=$?; echo "failed: $rc $ROBOT_LAST_HTTP $ROBOT_LAST_BODY"'; } | piece robot
both robot bash "$WORK/robot.sh"
each robot "Robot gets the login" sent GET /server/192.0.2.10 "#ws+fake:$ROBOT_PW"
each robot "the rescue system is seen" out_has "rescue: active"
each robot "the rest of the answer is kept" out_has "ip: 192.0.2.10"
each robot "code and body of a refused request are kept" out_has 'failed: 22 401 {"error":{"code":"UNAUTHORIZED"}}'

# An answer with a line break before the value, and one that broke off (curl ends with an error): nothing of the
# value is shown or kept for the callers' messages, and what the callers use is still there.
odd_answers() { # odd_answers <tag> <field with a credential> <a field that callers use>
  local v='LEAK"q" \\ x'; v=$(jq -n --arg v "$v" '$v')
  export STUB_ANSWER STUB_CODE=200
  STUB_ANSWER=$(printf '{"server":{"name":"n1","%s":\n  %s,\n"id": 7}}' "$2" "$v")
  both "$1-break" bash "$WORK/$1.sh"
  each "$1-break" "says what was kept" out_has '"name":"n1"'
  each "$1-break" "the caller gets the other fields" out_has 'id: 7'
  STUB_ANSWER=$(printf '{"server":{"name":"n1","%s":"LEAKcut' "$2")
  both "$1-cut" bash "$WORK/$1.sh"
  each "$1-cut" "says that it is not readable" out_has "(no readable JSON, ${#STUB_ANSWER} bytes, not shown)"
  STUB_CURL_FAILS=18 both "$1-fails" bash "$WORK/$1.sh"
  each "$1-fails" "curl's message is shown" out_has "curl: (18) transfer closed"
  unset STUB_ANSWER STUB_CODE
}
{ fn "$B" robot::read_credentials robot::api
  echo 'DEBUG=true; robot::read_credentials; robot::api GET /server >/dev/null || true; echo "last: $ROBOT_LAST_BODY"
    echo "id: $(robot::api GET /server | jq .server.id 2>/dev/null)"'; } | piece robot-odd
odd_answers robot-odd password
for f in baremetal cloud; do
  { fn "$T/provision-hetzner-$f.sh" tailscale::read_api_token tailscale::api
    echo 'DEBUG=true; tailscale::read_api_token; tailscale::api GET /tailnet/-/keys/1 >/dev/null || echo "rc: $?"; echo "last: $TS_LAST_BODY"
      echo "id: $(tailscale::api GET /tailnet/-/keys/1 | jq .server.id 2>/dev/null)"'; } | piece "ts-$f"
  odd_answers "ts-$f" key
  each "ts-$f-fails" "the exit code is named" out_has "last: (curl failed with exit code 18)"
done
{ fn "$B" tailscale::read_api_token tailscale::get_tailnet tailscale::create_authkey
  echo 'DEBUG=true; tailscale::read_api_token; tailscale::get_tailnet() { echo t1; }; rc=0
    provision::xtrace_off; key=$(tailscale::create_authkey h1) || rc=$?; [[ -z $key ]] || echo got-a-key; provision::xtrace_restore; echo "rc: $rc"'; } | piece authkey
both authkey bash "$WORK/authkey.sh"
each authkey "the caller gets the key" out_has got-a-key
STUB_CURL_FAILS=18 both authkey-fails bash "$WORK/authkey.sh"
each authkey-fails "a failure is a failure" out_has "rc: 1"
each authkey-fails "curl's message is shown" out_has "curl: (18) transfer closed"
{ fn "$C" hcloud::api; echo 'DEBUG=true; provision::xtrace_off; HCLOUD_TOKEN=$1; provision::xtrace_restore; HCLOUD_API=https://api.hetzner.cloud/v1
    hcloud::api GET /servers/7 >/dev/null || echo "rc: $?"; echo "last: $HCLOUD_LAST_BODY"
    echo "id: $(hcloud::api GET /servers/7 | jq .server.id 2>/dev/null)"'; } | piece hcloud
set_token() { sed -i.bak 's/HCLOUD_TOKEN=\$1/HCLOUD_TOKEN=LEAKhcloud/' "$WORK/hcloud.sh"; }; set_token
odd_answers hcloud root_password
each hcloud-fails "the exit code is named" out_has "last: (curl failed with exit code 18)"
# Harbor: the answer that creates the robot account of the runners holds its secret.
harbor_robot=$(awk '/^  info "Creating robot account .runner. for GitHub Actions/ { on = 1 } on { print } /Failed to create robot account/ { last = 1 } last && /^}/ { exit }' "$T/k3s/harbor.sh")
{ echo 'NAMESPACE_HARBOR=harbor api_url=https://harbor.fake.example.com/api/v2.0 curl_args=(-sS) admin_password=x
  admin_curl() { shift; curl "$@"; }; create() {'; printf '%s\n' "$harbor_robot"; echo 'provision::without_xtrace create'; } | piece harbor
both harbor bash "$WORK/harbor.sh"
each harbor "the Secret has the robot's secret" state_got secrets/harbor/harbor-robot-runner/password "$STUB_ROBOT_SECRET"
STUB_CURL_FAILS=18 both harbor-fails bash "$WORK/harbor.sh"
each harbor-fails "says that it failed" out_has "Failed to create robot account (HTTP 000)"
each harbor-fails "curl's message is shown" out_has "curl: (18) transfer closed"

# The two values that a Hetzner script reads from a server: the kubeconfig, and the token that joins a worker.
export STUB_KUBECONFIG=$'apiVersion: v1\nclusters:\n- cluster:\n    server: https://127.0.0.1:6443\n  name: default\nusers:\n- user:\n    client-key-data: LEAKkubeconfig\n' STUB_NODE_TOKEN='K10LEAKnode::server:x'
mkdir -p "$WORK/root/tools/sops"; echo 'exit 0' >"$WORK/root/tools/sops/kubeconfig.sh"; chmod +x "$WORK/root/tools/sops/kubeconfig.sh"
for f in baremetal cloud; do
  src="$T/provision-hetzner-$f.sh" vars='SSH_PORT=22 SSH_PORT_FINAL=22 SSH_HOST=192.0.2.11 SSH_OPTS=(-q) MASTER_HOSTNAME=m1 TAILSCALE_IP=100.64.0.1 SKIP_TAILSCALE=true K3S_VERSION=v1
    MASTER_VLAN_IP=198.51.100.1 MASTER_PRIVATE_IP=198.51.100.1 VLAN_IP_ADDR=198.51.100.2 PRIVATE_IP_ADDR=198.51.100.2 NODE_NAME=w1 TAILSCALE_IP_AFTER_REBOOT=""
    tailscale::read_api_token() { return 1; }'
  { echo "$vars"; printf 'ENV_DIR=%q REPO_ROOT=%q\n' "$WORK/$f-env" "$WORK/root"; fn "$src" kubeconfig_not_fetched fetch_kubeconfig
    echo 'fetch_kubeconfig h1 100.64.0.1; : "the trace is back"'; } | piece "kubeconfig-$f"
  both "kubeconfig-$f" bash "$WORK/kubeconfig-$f.sh"
  check "kubeconfig-$f: the file is written, with the address of the server" has "$WORK/$f-env/kubeconfig.yaml" "server: https://100.64.0.1:6443"
  check "kubeconfig-$f: the file has the key" has "$WORK/$f-env/kubeconfig.yaml" "client-key-data: LEAKkubeconfig"
  check "kubeconfig-$f: only the operator can read it" test "$(ls -l "$WORK/$f-env/kubeconfig.yaml" | cut -c1-10)" = -rw-------
  check "kubeconfig-$f-x: the trace comes back" traced "kubeconfig-$f-x" 'the trace is back'
  STUB_SSH_FAILS=1 run "kubeconfig-$f-fails" bash -x "$WORK/kubeconfig-$f.sh"
  check "kubeconfig-$f-fails: the run stops" rc_is "kubeconfig-$f-fails" 1
  check "kubeconfig-$f-fails: says why" out_has "kubeconfig-$f-fails" "cannot be read or is empty"

  # From the token to the script that the worker gets on stdin.
  { echo "$vars"; awk '/^      # (Check if K3S_TOKEN is already provided|Get master node token)/ { on = 1 } on { print } on && /^AGENT$/ { exit }' "$src"
    echo ': "the trace is back"'; } | piece "join-$f"
  both "join-$f" bash "$WORK/join-$f.sh"
  each "join-$f" "the worker gets the token" state_has ssh.stdin "export K3S_TOKEN=\"$STUB_NODE_TOKEN\""
  check "join-$f-x: the trace comes back" traced "join-$f-x" 'the trace is back'
  K3S_TOKEN=LEAKown-token both "join-$f-own" bash "$WORK/join-$f.sh"
  each "join-$f-own" "the worker gets the token of the environment" state_has ssh.stdin 'export K3S_TOKEN="LEAKown-token"'
  STUB_SSH_FAILS=1 run "join-$f-fails" bash -x "$WORK/join-$f.sh"
  check "join-$f-fails: the run stops" rc_is "join-$f-fails" 1
  check "join-$f-fails: says why" out_has "join-$f-fails" "Failed to retrieve master node token"
done

for f in baremetal cloud; do
  { fn "$T/provision-hetzner-$f.sh" cloudflare::read_token cloudflare::api cloudflare::create_or_update_dns_record
    echo 'DEBUG=true; cloudflare::read_token; cloudflare::create_or_update_dns_record z1 app.example.com 192.0.2.10'; } | piece "cf-$f"
  both "cf-$f" bash "$WORK/cf-$f.sh"
  each "cf-$f" "Cloudflare gets the token, to read" sent GET /zones/z1/dns_records "Bearer $CF"
  each "cf-$f" "Cloudflare gets the token, to write" sent PUT /zones/z1/dns_records "Bearer $CF"
done
echo 'provision::cloudflare_read_token; provision::cloudflare_create_or_update_dns_record z1 app.example.com 192.0.2.10' | piece cf-common
both cf-common bash "$WORK/cf-common.sh"
each cf-common "Cloudflare gets the token, to read" sent GET /zones/z1/dns_records "Bearer $CF"
each cf-common "Cloudflare gets the token, to write" sent PUT /zones/z1/dns_records "Bearer $CF"

sed 's/^    //' "$T/provision-gpu-host.sh" >"$WORK/gpu-src"
{ echo 'TAILSCALE_TAG=tag:fake SSH_OPTS=(-q) SSH_TARGET=admin@192.0.2.11'; fn "$WORK/gpu-src" gpu_tailscale_join; echo 'provision::without_xtrace gpu_tailscale_join; echo "ip: $TS_IP"'; } | piece gpu-join
both gpu-join bash "$WORK/gpu-join.sh"
each gpu-join "Tailscale gets the API key" sent POST /tailnet/-/keys "$TS:"
each gpu-join "the server joins with the new key, name and tag" state_got sudo "$(printf '%s\n' tailscale up --authkey "$STUB_AUTHKEY" --ssh --hostname fake --advertise-tags=tag:fake)"$'\n'
each gpu-join "the address is read" out_has "ip: 100.64.0.1"

# Nexus: curl runs in the pod
nexus_vars='NAMESPACE_NEXUS=nexus NEXUS_HOST=nexus.fake.example.com NEXUS_API_HOST=nexus-api.fake.example.com'
new_user='{"userId":"deployment","firstName":"Deployment","lastName":"User","emailAddress":"deployment@local","password":"'"$STUB_RAND"'","status":"active","roles":["nx-admin"]}'
{ echo "$nexus_vars"; fn "$T/k3s/nexus.sh" nexus_curl configure_nexus_security configure_maven_repositories configure_npm_repositories write_local_env_file
  echo 'configure_nexus_security; configure_maven_repositories; configure_npm_repositories; write_local_env_file'; } | piece nexus
both nexus bash "$WORK/nexus.sh"
each nexus "the user is made with the new password" sent POST /security/users "admin:$ADMIN_PW" "$new_user"
each nexus "the Secret has the same password" state_got secrets/nexus/nexus-deployment-credentials/password "$STUB_RAND"
each nexus "the Secret has the user" state_got secrets/nexus/nexus-deployment-credentials/username deployment
each nexus "Maven repositories are made with the login" sent POST /repositories/maven/ "admin:$ADMIN_PW"
each nexus "npm repositories are made with the login" sent POST /repositories/npm/ "admin:$ADMIN_PW"
each nexus "the realms are set with the login" sent PUT /security/realms/active "admin:$ADMIN_PW"
check "nexus: the local file has the password" has "$FAKE/secrets.plain/nexus-env.sh" "launchctl setenv NEXUS_PASSWORD $STUB_RAND"
{ echo "$nexus_vars"; fn "$T/k3s/nexus.sh" store_admin_password; echo 'store_admin_password'; } | piece nexus-admin
no_admin() { rm -r "$STUB_STATE/secrets/nexus/nexus-admin-credentials"; }
BEFORE=no_admin; export STUB_INITIAL="$ADMIN_PW"
both nexus-admin bash "$WORK/nexus-admin.sh"
unset BEFORE STUB_INITIAL
each nexus-admin "the Secret has the first password" state_got secrets/nexus/nexus-admin-credentials/password "$ADMIN_PW"

mkdir -p "$WORK/root/tools/sops"; echo 'exit 0' >"$WORK/root/tools/sops/encrypt.sh"; chmod +x "$WORK/root/tools/sops/encrypt.sh"
{ echo "$nexus_vars NAMESPACE_VPN=vpn AWG_LISTEN_PORT=51820 NEXUS_READER_USER=vpn-reader NEXUS_READER_ROLE=vpn-read SECRET_FILE=awg.secret.yaml"
  printf 'REPO_ROOT=%q PLAIN_FILE=%q\n' "$WORK/root" "$FAKE/secrets.plain/awg.secret.yaml"
  fn "$T/k3s/amneziawg.sh" rand_between nexus_curl nexus_api ensure_nexus_reader generate_secrets; echo generate_secrets; } | piece awg
for STUB_NEXUS_USERS in '[]' '[{"userId":"vpn-reader"}]'; do
  export STUB_NEXUS_USERS
  t=awg-new; [[ $STUB_NEXUS_USERS == '[]' ]] || t=awg-reset
  both $t bash "$WORK/awg.sh"
  pass=LEAKrandGen1   # STUB_RAND without /, + and =, as the script makes it
  if [[ $t == awg-new ]]; then
    each $t "the user is made with the new password" sent POST /security/users "admin:$ADMIN_PW" \
      '{"userId":"vpn-reader","firstName":"VPN","lastName":"Reader","emailAddress":"vpn-reader@local","password":"'$pass'","status":"active","roles":["vpn-read"]}'
  else
    each $t "the user gets the new password" sent PUT /security/users/vpn-reader/change-password "admin:$ADMIN_PW" $pass
  fi
  check "$t: the file has the same password" has "$FAKE/secrets.plain/awg.secret.yaml" "  password: $pass"
  check "$t: the trace does not have the private key" hasnt "$WORK/$t-x.out" "$(sed -n 's/.*PrivateKey = //p' "$FAKE/secrets.plain/awg.secret.yaml")"
done
unset STUB_NEXUS_USERS

# Scylla: cqlsh runs in the pod
scylla_vars='NAMESPACE_SCYLLA=scylla SCYLLA_POD=scylla-0 SUPERUSER_SECRET=scylla-superuser'
{ echo "$scylla_vars"; fn "$T/k3s/scylla.sh" superuser_pass cqlsh_stdin cql; echo 'cql "$1"'; } | piece cql
cql_secret() { secret scylla scylla-superuser password "$CQL_PW"; }
statement="CREATE KEYSPACE k WITH replication = {'class': 'X', 'dc': 1}; -- \"q\" \\ \$x é %s"
BEFORE=cql_secret
both cql bash "$WORK/cql.sh" "$statement"
each cql "cqlsh gets the password" state_got cql.password "$CQL_PW"$'\n'
each cql "cqlsh gets the statement" state_got cql.statement "$statement"$'\n'
files_gone() { [[ -s "$WORK/$1.state/cql.file" && ! -e "$(cat "$WORK/$1.state/cql.file")" ]]; }
each cql "the files in the pod are gone" files_gone
STUB_CQL_FAILS=2 run cql-fails bash "$WORK/cql.sh" "$statement"
check "cql-fails: cqlsh's exit code is passed on" rc_is cql-fails 2
check "cql-fails: the files in the pod are gone" files_gone cql-fails
unset BEFORE
{ echo "$scylla_vars"; fn "$T/k3s/scylla.sh" superuser_pass cqlsh_stdin cql cql_private ensure_superuser_secret; echo ensure_superuser_secret; } | piece rotate
both rotate bash "$WORK/rotate.sh"
rotated=LEAKrand_Gen-1=   # STUB_RAND as the script makes it safe for a URL
each rotate "cqlsh logs in with the default password" state_got cql.password $'cassandra\n'
each rotate "cqlsh gets the new password" state_got cql.statement "ALTER ROLE cassandra WITH PASSWORD = '$rotated';"$'\n'
each rotate "the Secret has the new password" state_got secrets/scylla/scylla-superuser/password "$rotated"

# Kafka: a run keeps the application's password
{ echo 'NAMESPACE_KAFKA=kafka KAFKA_SUPERUSER=admin ROTATE_PASSWORD=false KAFKA_TXN_PREFIX="" KAFKA_CLUSTER_NAME=kafka BOOTSTRAP_SERVERS=kafka:9092'
  echo 'USERS_SUBDIR=kafka-users USERS_DIR=$ENVS_ROOT/fake/kafka-users SUPERUSER_SECRET=kafka-admin; require_broker() { :; }'
  fn "$T/k3s/kafka.sh" secret_field superuser_creds show_credentials provision_credentials; echo '"$@"'; } | piece kafka
KAFKA_PW='LEAKkafka/x+$1='
kafka_secret() { secret kafka app1-kafka-password password "$KAFKA_PW"; secret kafka kafka-admin password "$KAFKA_PW"; }
BEFORE=kafka_secret
both kafka bash "$WORK/kafka.sh" provision_credentials app1
each kafka "the application's Secret has the password" state_got secrets/default/app1-kafka/KAFKA_PASSWORD "$KAFKA_PW"
each kafka "the user's Secret keeps the password" state_got secrets/kafka/app1-kafka-password/password "$KAFKA_PW"
run kafka-show bash -x "$WORK/kafka.sh" show_credentials
check "kafka-show: prints the password" has "$WORK/kafka-show.stdout" "KAFKA_PASSWORD=$KAFKA_PW"
check "kafka-show: not in the trace" no_secret "$WORK/kafka-show.stderr"
unset BEFORE

# MySQL and PostgreSQL: the summary of a normal run, --watch sql and --dump-table
watch_sql() { echo 'watch() { local namespace=$1; case sql in'; sed -n '/^    sql)$/,/^      ;;$/p' "$1"; echo 'esac; }'; }
my='NAMESPACE_MYSQL=mysql MYSQL_CLUSTER_NAME=mysql-cluster ADMINER_HOST=adminer.fake.example.com ENFORCE_POMERIUM=true SKIP_ADMINER=false
get_mysql_host() { echo mysql.fake; }; get_mysql_pod() { echo pod-0; }; mysql_root() { echo 1; }; mysql_root_tty() { echo "tty: $1"; }'
{ echo "$my"; fn "$T/k3s/mysql.sh" get_mysql_root_password dump_table; watch_sql "$T/k3s/mysql.sh"
  echo 'if [[ $1 != summary ]]; then "$@"; exit; fi'; echo 'if [[ "$SKIP_ADMINER" != "true" ]]; then'
  sed -n '/^  info "Adminer Web Interface:"/,$p' "$T/k3s/mysql.sh"; } | piece mysql
both mysql-sum bash "$WORK/mysql.sh" summary
each mysql-sum "says how to show the password" out_has "tools/k3s/mysql.sh fake --show-credentials"
each mysql-sum "names the Secret" out_has "Secret mysql/mysql-cluster-secrets, key root"
each mysql-sum "has host and user" out_has $'MYSQL_HOST=mysql.fake\nMYSQL_PORT=3306\nMYSQL_USERNAME=root'
both mysql-sql bash "$WORK/mysql.sh" watch mysql
each mysql-sql "opens the client" out_has "tty: pod-0"
both mysql-dump bash "$WORK/mysql.sh" dump_table t1 app
each mysql-dump "mysqldump gets the password" state_got mysql.password "$MY_PW"
each mysql-dump "the dump is printed" out_has "-- a dump"
{ echo 'NAMESPACE_POSTGRES=postgres PGWEB_HOST=pgweb.fake.example.com SKIP_PGWEB=false ENFORCE_POMERIUM=true'
  fn "$T/k3s/postgres.sh" dump_table; watch_sql "$T/k3s/postgres.sh"
  echo 'if [[ $1 != summary ]]; then "$@"; exit; fi'; sed -n '/^# Output actual credentials for easy/,$p; /^# Where to connect, and where the password is/,$p' "$T/k3s/postgres.sh"; } | piece postgres
both pg-sum bash "$WORK/postgres.sh" summary
each pg-sum "says how to show the password" out_has "tools/k3s/postgres.sh fake --show-credentials"
each pg-sum "names the Secret" out_has "Secret postgres/postgres-cluster-app, key password"
both pg-sql bash "$WORK/postgres.sh" watch postgres
each pg-sql "opens psql as the superuser" args_have "psql -U postgres -d postgres"
both pg-dump bash "$WORK/postgres.sh" dump_table t1 app
each pg-dump "dumps the table as the superuser" args_have "pg_dump -U postgres -d app -t t1"

# --- d. failures ------------------------------------------------------------------------------------------------
# A value that cannot be read stops the run before anything is sent; no value of it is shown.
no_harbor() { rm -r "$STUB_STATE/secrets/harbor"; }
BEFORE=no_harbor
run no-harbor bash -x "$T/k3s/registry-credentials.sh" fake app
check "no-harbor: the run fails" rc_is no-harbor 1
check "no-harbor: no empty password is written" test ! -e "$WORK/no-harbor.state/gh/fake-org/app/HARBOR_PASSWORD"
unset BEFORE
STUB_CODE=401 STUB_ANSWER='{"message":"Bad credentials"}' run refused bash -x "$T/k3s/registry-credentials.sh" fake app
check "refused: the run fails" rc_is refused 1
check "refused: GitHub's message is shown" has "$WORK/refused.out" "Bad credentials"
check "refused: no secret in the output" no_secret "$WORK/refused.out"
check "refused: nothing is written" test ! -e "$WORK/refused.state/gh"
echo 'V=""; rc=0; provision::apply_secret_value ns s k V || rc=$?; echo "empty: $rc"
  V=$1; rc=0; STUB_APPLY_FAILS=1 provision::apply_secret_value ns s k V || rc=$?; echo "failed: $rc"
  rc=0; provision::gh_secret_set N EMPTY --repo fake-org/app || rc=$?; echo "gh: $rc"; provision::is_set EMPTY || echo unset' | piece helpers
run helpers bash -x "$WORK/helpers.sh" "$NEXUS_PW"
check "helpers: an empty value is not written" has "$WORK/helpers.stdout" "empty: 1"
check "helpers: a failed write fails" has "$WORK/helpers.stdout" "failed: 1"
check "helpers: GitHub gets no empty value" has "$WORK/helpers.stdout" $'gh: 1'
check "helpers: kubectl's error is not shown" has "$WORK/helpers.stderr" "kubectl's error is not shown"
# The argument of this test script itself is set with the trace on, so look behind it.
check "helpers: nothing of it is in the error" hasnt "$WORK/helpers.stderr" "the patch:"

echo; if (( fails )); then echo "$fails check(s) failed"; exit 1; fi
echo "All checks passed"
