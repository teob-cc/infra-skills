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
#   0. the checks themselves find what they look for
#   a. what the stand-in reads from a curl config is what the real curl reads from it
#   a2. files with credentials (age keys, env.properties), read with the trace on
#   b. whole scripts: validate-keys, preflight-cluster, registry-credentials, provision-org-secrets,
#      setup-gh-runner, get-github-token, postgres-dump
#   c. parts of scripts: architecture-doc, the two Hetzner scripts, provision-gpu-host, nexus, amneziawg,
#      scylla, mysql, postgres; and, whole, join-worker and grafana-remote-prometheus, the phases of migrate-apps
#   d. a value arrives exactly as it is, through YAML, a shell file or stdin, whatever characters it has
#   e. failures: what is shown, that the run stops, and that nobody is locked out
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
export STUB_ROBOT_SECRET="LEAKhr$ODD" STUB_AUTHKEY='tskey-auth-LEAKkey-1' STUB_RAND='LEAKrand/Gen+1/abcdefghijklmnopq'   # as long as 24 bytes in base64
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
# The answer that creates a server holds its root password, and the trace is on in the caller.
{ fn "$C" hcloud::api hcloud::last_error hcloud::create_server; echo 'HCLOUD_API=https://api.hetzner.cloud/v1 HCLOUD_TOKEN=x HCLOUD_LABELS_JSON={}
    hcloud::create_server n1 cx33 ubuntu-24.04 hel1 11 "#cloud-config" || echo "rc: $?"
    echo "set: ${HCLOUD_SERVER_ID:-} ${HCLOUD_PUBLIC_IP:-} ${HCLOUD_CREATE_ACTION_ID:-}"
    rebuilt=$(hcloud::api POST /servers/7/actions/rebuild "{}") || :; echo "rebuild: $rebuilt"'; } | piece hcloud-create
created='{"server":{"id":7,"public_net":{"ipv4":{"ip":"192.0.2.9"}}},"action":{"id":8},"root_password":"LEAKroot"}'
export STUB_CODE=201
STUB_ANSWER=$created both hcloud-create bash "$WORK/hcloud-create.sh"
each hcloud-create "id, address and action are set" out_has "set: 7 192.0.2.9 8"
each hcloud-create "another call's answer has the rest" out_has 'rebuild: {"server":{"id":7,'
STUB_ANSWER=${created%??} both hcloud-create-cut bash "$WORK/hcloud-create.sh"
each hcloud-create-cut "fails" out_has "rc: 1"
each hcloud-create-cut "says that the server may exist" out_has "The server may exist"
unset STUB_CODE
# Harbor: the answer that creates the robot account of the runners holds its secret.
harbor_robot=$(awk '/^  info "Creating robot account .runner. for GitHub Actions/ { on = 1 } on { print } /Failed to create robot account/ { last = 1 } last && /^}/ { exit }' "$T/k3s/harbor.sh")
{ echo 'NAMESPACE_HARBOR=harbor api_url=https://harbor.fake.example.com/api/v2.0 curl_args=(-sS) admin_password=x
  admin_curl() { shift; curl "$@"; }; create() {'; printf '%s\n' "$harbor_robot"; echo 'provision::without_xtrace create'; } | piece harbor
both harbor bash "$WORK/harbor.sh"
each harbor "the Secret has the robot's secret" state_got secrets/harbor/harbor-robot-runner/password "$STUB_ROBOT_SECRET"
STUB_CURL_FAILS=18 both harbor-fails bash "$WORK/harbor.sh"
each harbor-fails "says that it failed" out_has "Failed to create robot account (HTTP 000)"
each harbor-fails "curl's message is shown" out_has "curl: (18) transfer closed"

# An answer to a request that carried a login is filtered before it is shown, whoever gives it.
refused_answer() { # refused_answer <piece> <texts that are shown, one per line>
  local w
  STUB_CODE=418 STUB_ANSWER='{"success":false,"errors":[{"message":"no such thing"}],"result":[],"token":"LEAKecho"}' run "answer-$1" bash "$WORK/$1.sh"
  check "answer-$1: no secret in the output" no_secret "$WORK/answer-$1.out"
  while IFS= read -r w; do check "answer-$1: says '$w'" out_has "answer-$1" "$w"; done <<<"$2"
  check "answer-$1: shows the answer without the credential" out_has "answer-$1" '"errors":[{"message":"no such thing"}]'
}
{ echo 'NAMESPACE_HARBOR=harbor HARBOR_HOST=harbor.fake.example.com; admin_curl() { shift; case "$*" in *page_size*) echo "[{\"name\":\"dockerhub\",\"id\":1}]" ;; */projects/library) echo "{\"project_id\":1}" ;; *) curl "$@" ;; esac; }'
  fn "$T/k3s/harbor.sh" configure_harbor_resources configure_harbor_retention_gc
  echo 'configure_harbor_resources x https://harbor.fake.example.com/api/v2.0 || :; configure_harbor_retention_gc x https://harbor.fake.example.com/api/v2.0'; } | piece harbor-refused
refused_answer harbor-refused $'registry endpoint (HTTP 418)\nproxy cache project (HTTP 418)\nretention policy (HTTP 418)\nGC schedule (HTTP 418)'
{ echo 'ORG=o GH_TOKEN=x GROUP_NAME=g group= spec="{}"'; fn "$T/k3s/public-runners.sh" github_api
  grep -E '^(body|code)\(\)' "$T/k3s/public-runners.sh"; sed -n '/^if \[\[ -z "\$group" \]\]; then$/,/^fi$/p' "$T/k3s/public-runners.sh"; } | piece runner-group
refused_answer runner-group "Could not create runner group 'g' (HTTP 418)"
{ fn "$B" cloudflare::api cloudflare::create_or_update_dns_record dns::validate_cloudflare
  echo 'DEBUG=true CF_API_TOKEN=x; cloudflare::read_token() { :; }
    cloudflare::create_or_update_dns_record z1 app.example.com 192.0.2.10 || :; dns::validate_cloudflare || :'; } | piece cf-refused
refused_answer cf-refused $'Failed to create DNS record\nCreate response: {"success":false\nCloudflare zone not found\nRaw API response'

# The registry credential on the server node, while another run writes the same file through a fixed name.
{ echo 'SKIP_NODE_AUTH=false NODE_SSH_HOST=192.0.2.10 NODE_SSH_USER=root HARBOR_HOST=harbor.fake.example.com NODE_PULL_USER="robot\$pull"'
  echo 'ssh() { local c=${!#}; case $c in *systemctl*) ;; *"cat > "*) PATH=$REAL_PATH sh -c "${c//\/etc\/rancher\/k3s/$STUB_STATE/k3s}" ;; esac; }
    mkdir "$STUB_STATE/k3s"; echo other >"$STUB_STATE/k3s/registries.yaml.tmp"'
  fn "$T/k3s/harbor.sh" ensure_node_registry_auth; echo 'provision::without_xtrace ensure_node_registry_auth || :'; } | piece node-auth
NODE_PULL_PASS=$ROBOT_PW both node-auth bash "$WORK/node-auth.sh"
for t in node-auth node-auth-x; do
  check "$t: the node gets the credential" test "$(yq -r '.configs."harbor.fake.example.com".auth.password' "$WORK/$t.state/k3s/registries.yaml")" = "$ROBOT_PW"
  check "$t: only root can read it" test "$(ls -l "$WORK/$t.state/k3s/registries.yaml" | cut -c1-10)" = -rw-------
  check "$t: the other run's file is not touched, and none is left" \
    test "$(ls "$WORK/$t.state/k3s" | tr '\n' ' ')$(cat "$WORK/$t.state/k3s/registries.yaml.tmp")" = "registries.yaml registries.yaml.tmp other"
done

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
  # Merged into the operator's own file, through a file of this run, while another run has its own.
  mkdir -p "$HOME/.kube"; echo old >"$HOME/.kube/config"; chmod 644 "$HOME/.kube/config"
  echo 'echo LEAKother >"$HOME/.kube/config.tmp"' >"$WORK/other-merge.sh"
  STUB_MEANWHILE="$WORK/other-merge.sh" run "kubeconfig-$f-merge" bash "$WORK/kubeconfig-$f.sh"
  check "kubeconfig-$f-merge: ends well" rc_is "kubeconfig-$f-merge" 0
  check "kubeconfig-$f-merge: the operator's file has the merged answer" has "$HOME/.kube/config" "https://192.0.2.10:6443"
  check "kubeconfig-$f-merge: only the operator can read it" test "$(ls -l "$HOME/.kube/config" | cut -c1-10)" = -rw-------
  check "kubeconfig-$f-merge: the other run's file is not touched" got "$HOME/.kube/config.tmp" $'LEAKother\n'
  check "kubeconfig-$f-merge: no file of this run is left" test "$(ls -A "$HOME/.kube" | tr '\n' ' ')" = "config config.tmp "
  rm -r "$HOME/.kube"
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

# join-worker.sh, the whole script: where it gets the token, what it does with it on a node that is joined, parked
# or new, and the registry credentials.
JW="$T/k3s/join-worker.sh"
export STUB_AGENT_TOKEN='K10LEAKagent::node:x' STUB_BOOT_TOKEN='K10LEAKboot::abc123.leak5678leak1234'
export STUB_REGISTRIES=$'mirrors:\n  docker.io: {endpoint: ["https://harbor.fake.example.com"]}\nconfigs:\n  harbor.fake.example.com:\n    auth: {username: pull, password: LEAKnodepull}\n'
: >"$FAKE/kubeconfig.yaml"; mkdir -p "$FAKE/w1" "$FAKE/acme-1"
printf 'EXTERNAL_IP=192.0.2.12\nVLAN_IP=198.51.100.3/24\nMASTER_VLAN_IP=198.51.100.1/24\nMASTER_HOSTNAME=m1\nAPI_KEY="LEAKenv pw"\n' | tee "$FAKE/w1/env.properties" >"$FAKE/acme-1/env.properties"
agent_env() { printf "K3S_TOKEN='%s'\nK3S_URL='https://198.51.100.9:6443'\n" "$1"; }   # the agent's env file
old_server() { agent_env K10LEAKold::server:y >"$STUB_STATE/agent.env"; }
same_token() { agent_env "$STUB_NODE_TOKEN" >"$STUB_STATE/agent.env"; printf '%s\n' "${STUB_REGISTRIES%$'\n'}" >"$STUB_STATE/registries.yaml"; }
old_agent() { agent_env K10LEAKold::node:y >"$STUB_STATE/agent.env"; }
part_hidden() { out_hasnt "$1" leak5678leak1234 && args_havent "$1" leak5678leak1234; }   # the secret part of the bootstrap token

STUB_NODE=1 BEFORE=old_server both jw-joined bash "$JW" fake w1 --ssh-user admin --token server
each jw-joined "the agent gets the token, and nothing else changes" state_got agent.env "$(agent_env "$STUB_NODE_TOKEN")"$'\n'
each jw-joined "the agent is restarted" args_have "systemctl restart --no-block k3s-agent"
each jw-joined "the node gets the server's registries.yaml" state_got registries.yaml "$STUB_REGISTRIES"
check "jw-joined-x: the trace comes back after the token" traced jw-joined-x 'trap delete_bootstrap_token EXIT'
check "jw-joined-x: and after the registry credentials" traced jw-joined-x 'K3S_CONFIG='
check "jw-joined-x: and after the switch" traced jw-joined-x 'TOKEN_SWITCHED=true'
STUB_NODE=1 BEFORE=same_token both jw-same bash "$JW" fake w1 --ssh-user admin --token server
each jw-same "an agent that has the token is left alone" args_havent "sed -i"
each jw-same "and not restarted" args_havent "systemctl restart"
each jw-same "the registries.yaml is up to date" out_has "registries.yaml already up to date"
STUB_NODE=1 BEFORE=old_server both jw-boot-joined bash "$JW" fake w1 --ssh-user admin --token bootstrap
each jw-boot-joined "the server token is replaced" state_got agent.env "$(agent_env "$STUB_BOOT_TOKEN")"$'\n'
each jw-boot-joined "the secret part is nowhere" part_hidden
STUB_NODE=1 BEFORE=old_agent both jw-boot-kept bash "$JW" fake w1 --ssh-user admin --token bootstrap
each jw-boot-kept "an agent without a server token keeps its own" state_got agent.env "$(agent_env K10LEAKold::node:y)"$'\n'
STUB_TOKEN_STATE=separate BEFORE=old_server both jw-parked bash "$JW" fake w1 --ssh-user admin --token agent
each jw-parked "the agent gets the token and the server's address" state_got agent.env \
  "$(agent_env "$STUB_AGENT_TOKEN" | sed s/198.51.100.9/198.51.100.1/)"$'\n'
both jw-new bash "$JW" fake w1 --ssh-user admin --token bootstrap
each jw-new "the installer gets the token on stdin" state_has ssh.stdin "export K3S_TOKEN=\"$STUB_BOOT_TOKEN\""
each jw-new "and the whole script" state_has ssh.stdin '[OK] k3s-agent is running'
each jw-new "the secret part is nowhere" part_hidden
each jw-new "says the id of the token" out_has "id abc123, valid 30m"
each jw-new "the bootstrap token is deleted at the end" args_have "sudo k3s token delete abc123"
each jw-new "the node gets the server's registries.yaml" state_got registries.yaml "$STUB_REGISTRIES"

# A tenant's node: its own robot in place of the platform's. Plain, and from the encrypted copy.
TENANT_PW="LEAKtenant$ODD"
tenant_file() { printf 'stringData:\n  registry: harbor.fake.example.com\n  username: robot$acme\n  password: '; printf '%s' "$1" | jq -Rs .; }
tenant_registries() { # <tag>: the mirrors, the tenant's robot, nothing of the platform's
  [[ "$(yq -o=json -I=0 . "$WORK/$1.state/registries.yaml")" == "$(jq -cn --arg p "$TENANT_PW" '{mirrors: {"docker.io": {endpoint: ["https://harbor.fake.example.com"]}},
    configs: {"harbor.fake.example.com": {auth: {username: "robot$acme", password: $p}}}}')" ]]; }
tenant_file "$TENANT_PW" >"$FAKE/secrets.plain/registry-tenant-acme.yaml"
both jw-tenant bash "$JW" fake acme-1 --ssh-user admin --tenant acme
each jw-tenant "the node gets the mirrors and the tenant's robot" tenant_registries
each jw-tenant "the installer gets the bootstrap token" state_has ssh.stdin "export K3S_TOKEN=\"$STUB_BOOT_TOKEN\""
each jw-tenant "the secret part is nowhere" part_hidden
mkdir -p "$FAKE/secrets.sops"; mv "$FAKE/secrets.plain/registry-tenant-acme.yaml" "$FAKE/secrets.sops/"
printf '#!/bin/bash\n[[ -z ${STUB_SOPS_FAILS:-} ]] || exit 1\ncat "${!#}"\n' >"$WORK/bin/sops"; chmod +x "$WORK/bin/sops"
both jw-sops bash "$JW" fake acme-1 --ssh-user admin --tenant acme
each jw-sops "the node gets the mirrors and the tenant's robot" tenant_registries

# A run that stops: nothing is shown, the exit code stays, and the bootstrap token is deleted, with the trace back.
jw_stops() { # jw_stops <tag> <text> <exit code> <argument...>
  local t=$1 text=$2 rc=$3; shift 3
  run "$t" bash -x "$JW" fake "$@"
  check "$t: the run stops" rc_is "$t" "$rc"
  check "$t: says why" out_has "$t" "$text"
  check "$t: no secret in an argument" no_secret "$WORK/$t.args"
  check "$t: no secret in the output" no_secret "$WORK/$t.out"
}
token_deleted() {
  check "$1: the bootstrap token is deleted" args_have "$1" "sudo k3s token delete abc123"
  check "$1: the trace is back for that" traced "$1" delete_bootstrap_token
  check "$1: the secret part is nowhere" part_hidden "$1"
}
STUB_SOPS_FAILS=1 jw_stops jw-nosops "Cannot decrypt" 1 acme-1 --ssh-user admin --tenant acme
token_deleted jw-nosops
tenant_file '' >"$FAKE/secrets.sops/registry-tenant-acme.yaml"
jw_stops jw-nopass "needs stringData.registry, .username and .password" 1 acme-1 --ssh-user admin --tenant acme
token_deleted jw-nopass
rm -r "$FAKE/secrets.sops" "$WORK/bin/sops"
STUB_SSH_REFUSES='*cat > /etc/rancher/k3s/registries.yaml*' jw_stops jw-noregistries "deleted" 255 w1 --ssh-user admin --token bootstrap
token_deleted jw-noregistries
STUB_SSH_REFUSES='*sed -i*' BEFORE=old_server STUB_NODE=1 jw_stops jw-noswitch "Switching the agent" 255 w1 --ssh-user admin --token bootstrap
token_deleted jw-noswitch
STUB_BOOT_TOKEN='K10LEAKboot::nothing' jw_stops jw-badtoken "Could not create a bootstrap token" 1 w1 --ssh-user admin --token bootstrap
STUB_NODE_TOKEN='' jw_stops jw-notoken "Could not read the server token" 1 w1 --ssh-user admin --token server
STUB_TOKEN_STATE=separate STUB_AGENT_TOKEN=$STUB_NODE_TOKEN jw_stops jw-wrongtoken "holds a server token; refusing" 1 w1 --ssh-user admin --token agent
rm -r "$FAKE/w1" "$FAKE/acme-1" "$FAKE/kubeconfig.yaml"; unset STUB_REGISTRIES

# grafana-remote-prometheus.sh, the whole script: the login of one cluster's export goes into the other's Secret.
# sops marks the values of a Secret and takes the marks off again.
cat >"$WORK/bin/sops" <<'STUB'
#!/bin/bash
if [[ $1 == -d ]]; then yq '.data[] |= sub("^ENC.(.*).$", "${1}")' "$2"; else yq '.data[] |= "ENC[" + . + "]"' "${!#}"; fi
STUB
chmod +x "$WORK/bin/sops"
mkdir -p "$ENVS/old"; cp "$FAKE/env.properties" "$ENVS/old/"; : >"$WORK/from.conf"; : >"$WORK/to.conf"
GRP_TO=(--to-envs-root "$ENVS" --to-kubeconfig "$WORK/to.conf")
GRP_FROM=(--from old --from-envs-root "$ENVS" --from-kubeconfig "$WORK/from.conf" --from-context stub-old)
exports() { rm -rf "$FAKE/secrets.sops"; secret observability prometheus-export username LEAKexporter; secret observability prometheus-export password "$NEXUS_PW"
  secret observability grafana-remote-prometheus other-password "$PG_PW"; }
linked() { exports; secret observability grafana-remote-prometheus old-username LEAKexporter; secret observability grafana-remote-prometheus old-password "$NEXUS_PW"; }
BEFORE=exports both grp-link bash "$T/k3s/grafana-remote-prometheus.sh" fake old "${GRP_FROM[@]}" "${GRP_TO[@]}"
each grp-link "the Secret gets exactly the password" state_got secrets/observability/grafana-remote-prometheus/old-password "$NEXUS_PW"
each grp-link "the other name's password stays" state_got secrets/observability/grafana-remote-prometheus/other-password "$PG_PW"
each grp-link "the names are shown" out_has "(names: old other )"
BEFORE=linked both grp-remove bash "$T/k3s/grafana-remote-prometheus.sh" fake old --remove "${GRP_TO[@]}"
each grp-remove "the other name's password stays" state_got secrets/observability/grafana-remote-prometheus/other-password "$PG_PW"
each grp-remove "only that name is left" out_has "(names: other )"
for t in grp-link grp-remove; do
  check "$t-x: the trace comes back after the Secret is read" traced "$t-x" 'provision::assert_plaintext_ignored'
  check "$t-x: and after the file is written" traced "$t-x" 'kto apply -f'
done
check "grp: no plaintext file is left" test ! -e "$FAKE/secrets.plain/grafana-remote-prometheus.yaml"
run grp-none bash -x "$T/k3s/grafana-remote-prometheus.sh" fake old "${GRP_FROM[@]}" "${GRP_TO[@]}"
check "grp-none: without an export it stops" rc_is grp-none 1
check "grp-none: with the trace back on" traced grp-none "err 'Could not read observability/prometheus-export"
rm -r "$ENVS/old" "$FAKE/secrets.sops" "$WORK/bin/sops"

# migrate-apps.sh: a rewritten value, the comparison with a Secret that is there, the roles' passwords, the logins.
REWRITE_PW="LEAKrewrite$ODD"$'\n  two: lines # "'
{ printf 'secretRewrites:\n  - {namespace: app, secret: app-db, key: tls.conf, value: '; printf '%s' "$REWRITE_PW" | jq -Rs . | tr -d '\n'; printf '}\n'
  printf '  - {namespace: app, secret: app-db, key: number, value: "007"}\n'; } >"$WORK/plan-values.yaml"
# A line break at the end, a number, an empty value that is meant; a value that is not there.
{ echo secretRewrites:; for v in 'a, value: "LEAKline\n"' 'b, value: 007' 'c, value: ""' 'd, value: ' 'e' 'f, value: {x: LEAKmap}'; do
    echo "  - {namespace: app, secret: app-db, key: $v}"; done; } >"$WORK/plan-edges.yaml"
printf 'secrets:\n  - {from: app, to: app, names: [app-db]}\n' >"$WORK/plan-same.yaml"
printf 'secrets:\n  - {from: nexus, to: app, names: [nexus-deployment-credentials]}\n' >"$WORK/plan-differs.yaml"
printf 'databases:\n  - {name: appdb, passwordFrom: {namespace: app, secret: app-db, key: password}}\n' >"$WORK/plan-roles.yaml"
app_db() { secret app app-db password "$PG_PW"; secret app app-db tls.conf LEAKbefore; secret app nexus-deployment-credentials password LEAKof-the-target; }
{ echo 'SRC_ENV=old DST_ENV=fake PLAN=$1 DBS=appdb YES=true; confirm() { :; }; pg_pods() { :; }; ks() { kubectl "$@"; }; kd() { kubectl "$@"; }'
  echo 'sx() { if [[ $* == *datdba* ]]; then echo app-owner; fi; }; dx() { kubectl -n postgres exec -i pod-0 -c postgres -- "$@"; }'
  grep '^pj*() ' "$T/migrate-apps.sh"; echo 'die() { err "$@"; exit 1; }'; fn "$T/migrate-apps.sh" same_secret_data phase_secrets phase_roles registry_login
  echo '"${@:2}"; echo went-on'; } | piece mg
with_broken() { # with_broken <tool> <pattern of its arguments> <command...>: for these it prints 5 bytes of its answer and fails
  local tool=$1 pattern=$2; shift 2
  mv "$WORK/bin/$tool" "$WORK/$tool.kept"
  printf '#!/bin/bash\nPATH=$REAL_PATH\nif [[ "$*" == %s ]]; then %s "$@" | head -c 5; exit 1; fi\nexec %s "$@"\n' "$pattern" "$tool" "$tool" >"$WORK/bin/$tool"
  chmod +x "$WORK/bin/$tool"; "$@"; mv "$WORK/$tool.kept" "$WORK/bin/$tool"
}
for t in docker helm; do printf '#!/bin/bash\nprintf "%s %%s\\n" "$*" >>"$STUB_LOG"; cat >"$STUB_STATE/%s.stdin"\n' "$t" "$t" >"$WORK/bin/$t"; chmod +x "$WORK/bin/$t"; done
BEFORE=app_db both mg-rewrite bash "$WORK/mg.sh" "$WORK/plan-values.yaml" phase_secrets
each mg-rewrite "the Secret gets exactly the value" state_got secrets/app/app-db/tls.conf "$REWRITE_PW"
each mg-rewrite "a value that looks like a number too" state_got secrets/app/app-db/number 007
each mg-rewrite "the other key stays" state_got secrets/app/app-db/password "$PG_PW"
check "mg-rewrite-x: the trace comes back" traced mg-rewrite-x 'echo went-on'
BEFORE=app_db both mg-same bash "$WORK/mg.sh" "$WORK/plan-same.yaml" phase_secrets
each mg-same "the same data is seen" out_has "exists on fake with identical data"
check "mg-same-x: the trace comes back" traced mg-same-x 'echo went-on'
BEFORE=app_db both mg-differs bash "$WORK/mg.sh" "$WORK/plan-differs.yaml" phase_secrets
each mg-differs "other data is seen" out_has "exists on fake with different data"
each mg-differs "and is left alone" state_got secrets/app/nexus-deployment-credentials/password LEAKof-the-target
# The statement as psql must read it: a quote in the password is doubled.
BEFORE=app_db both mg-roles bash "$WORK/mg.sh" "$WORK/plan-roles.yaml" phase_roles
each mg-roles "psql gets exactly the password" state_has exec.stdin "ALTER ROLE \"app-owner\" LOGIN PASSWORD '$(printf '%s' "$PG_PW" | sed "s/'/''/g")';"
each mg-roles "an error of psql does not quote the statement" args_have "VERBOSITY=terse"
check "mg-roles-x: the trace comes back" traced mg-roles-x 'echo went-on'
both mg-login bash "$WORK/mg.sh" - registry_login kubeconfig harbor.fake.example.com
each mg-login "docker gets the password on stdin" state_got docker.stdin "$HARBOR_PW"
each mg-login "helm too" state_got helm.stdin "$HARBOR_PW"
rm "$WORK/bin/docker" "$WORK/bin/helm"
# Each value as the plan has it, and no patch without one.
app_edges() { app_db; for k in a b c d e f; do secret app app-db "$k" LEAKbefore; done; }
BEFORE=app_edges run mg-edges bash "$WORK/mg.sh" "$WORK/plan-edges.yaml" phase_secrets
BEFORE=app_edges run mg-edges-x bash -x "$WORK/mg.sh" "$WORK/plan-edges.yaml" phase_secrets
for t in mg-edges mg-edges-x; do
  check "$t: no secret in an argument" no_secret "$WORK/$t.args"
  check "$t: no secret in the output" no_secret "$WORK/$t.out"
  check "$t: the run fails" rc_is "$t" 1
  check "$t: a line break at the end arrives" state_got "$t" secrets/app/app-db/a $'LEAKline\n'
  check "$t: a number as it is written" state_got "$t" secrets/app/app-db/b 007
  check "$t: an empty value in the plan is an empty value" state_got "$t" secrets/app/app-db/c ""
  for k in d e f; do
    check "$t: no value for $k, the old one stays" state_got "$t" "secrets/app/app-db/$k" LEAKbefore
    check "$t: and it says so for $k" out_has "$t" "secret app/app-db on fake: $k was not changed"
  done
done
# A tool that fails, after a part of its answer: nothing is written.
export BEFORE=app_db
with_broken yq "*'].value'*" run mg-no-yq bash "$WORK/mg.sh" "$WORK/plan-values.yaml" phase_secrets
with_broken jq "*data:*" run mg-no-jq bash "$WORK/mg.sh" "$WORK/plan-values.yaml" phase_secrets
with_broken base64 "*" run mg-no-base64 bash "$WORK/mg.sh" "$WORK/plan-values.yaml" phase_secrets
with_broken jq "*-cS*" run mg-same-unread bash "$WORK/mg.sh" "$WORK/plan-differs.yaml" phase_secrets
with_broken base64 "*" run mg-roles-base64 bash "$WORK/mg.sh" "$WORK/plan-roles.yaml" phase_roles
unset BEFORE
check "mg-same-unread: two failed reads are not the same data" out_hasnt mg-same-unread "identical data"
check "mg-same-unread: says so" out_has mg-same-unread "could not be compared"
check "mg-same-unread: the run fails" rc_is mg-same-unread 1
check "mg-no-base64: the Secret has the whole value" state_got mg-no-base64 secrets/app/app-db/tls.conf "$REWRITE_PW"
for tool in yq jq; do
  check "mg-no-$tool: the value stays" state_got "mg-no-$tool" secrets/app/app-db/tls.conf LEAKbefore
  check "mg-no-$tool: the run fails" rc_is "mg-no-$tool" 1
  check "mg-no-$tool: says that nothing was changed" out_has "mg-no-$tool" "tls.conf was not changed"
done
# The roles: no password, no statement.
line_break() { app_db; secret app app-db password $'LEAKline\n'; }
BEFORE=line_break both mg-roles-line bash "$WORK/mg.sh" "$WORK/plan-roles.yaml" phase_roles
each mg-roles-line "a line break at the end arrives" state_has exec.stdin $'LOGIN PASSWORD \'LEAKline\n\';'
empty_pw() { app_db; secret app app-db password ""; }
no_secret_there() { :; }
for v in empty_pw no_secret_there; do
  BEFORE=$v run "mg-roles-$v" bash "$WORK/mg.sh" "$WORK/plan-roles.yaml" phase_roles
done
for t in mg-roles-empty_pw mg-roles-no_secret_there mg-roles-base64; do
  check "$t: the run fails" rc_is "$t" 1
  check "$t: psql gets no statement" test ! -e "$WORK/$t.state/exec.stdin"
  check "$t: says that the role was not changed" out_has "$t" "role app-owner on fake was not changed"
done
STUB_EXEC_FAILS=1 BEFORE=app_db run mg-roles-psql bash "$WORK/mg.sh" "$WORK/plan-roles.yaml" phase_roles
check "mg-roles-psql: a statement that fails ends the run" rc_is mg-roles-psql 1
check "mg-roles-psql: says what to do" out_has mg-roles-psql "run this phase again"
STUB_APPLY_FAILS=1 BEFORE=app_db run mg-refused-x bash -x "$WORK/mg.sh" "$WORK/plan-values.yaml" phase_secrets
check "mg-refused-x: the run fails" rc_is mg-refused-x 1
check "mg-refused-x: no secret in an argument" no_secret "$WORK/mg-refused-x.args"
check "mg-refused-x: no secret in the output" no_secret "$WORK/mg-refused-x.out"
check "mg-refused-x: names the Secret and the key" out_has mg-refused-x "secret app/app-db on fake: tls.conf could not be rewritten"
check "mg-refused-x: goes on with the next one" out_has mg-refused-x "number could not be rewritten"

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
  pass=LEAKrandGen1abcdefghijklmnopqLEA   # 30 bytes of the stand-in without /, + and =, cut to 32, as the script makes it
  if [[ $t == awg-new ]]; then
    each $t "the user is made with the new password" sent POST /security/users "admin:$ADMIN_PW" \
      '{"userId":"vpn-reader","firstName":"VPN","lastName":"Reader","emailAddress":"vpn-reader@local","password":"'$pass'","status":"active","roles":["vpn-read"]}'
  else
    each $t "the user gets the new password" sent PUT /security/users/vpn-reader/change-password "admin:$ADMIN_PW" $pass
  fi
  check "$t: the file has the same password" test "$(yq -N -r '.stringData.password // ""' "$FAKE/secrets.plain/awg.secret.yaml" | grep .)" = "$pass"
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
rotated=LEAKrand_Gen-1_abcdefghijklmnopq   # STUB_RAND as the script makes it safe for a URL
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

# --- d. a value arrives exactly as it is ------------------------------------------------------------------------
# What YAML or a shell reads as something else when it is not quoted.
ODD_VALUES=("$NEXUS_PW" 'LEAK #x: y' ' LEAK, blanks ' 012345 true null '1e3' "LEAK'\"\\" $'LEAKline\n')
yaml_is() { # yaml_is <file> <path> <value>: a string, and this one
  [[ "$(yq -o=json "$1" | jq -s "[.[] | $2 // empty][0]")" == "$(printf '%s' "$3" | jq -Rs .)" ]]
}
all_odd() { # all_odd <check name> <function>: the function gets each value, and the tag of a run; names the first bad one
  local v i=0 bad=""
  for v in "${ODD_VALUES[@]}"; do i=$((i+1)); "$2" "$v" "odd-$i" || bad+=" $i"; done
  [[ -z $bad ]] || echo "  values that did not arrive:$bad"
  check "$1" test -z "$bad"
}

# The generated zsh files, read by zsh (bash reads them the same way, where there is no zsh).
printf '#!/bin/bash\nmkdir -p "$STUB_STATE/launchctl"; printf %%s "$3" >"$STUB_STATE/launchctl/$2"\n' >"$WORK/bin/launchctl"; chmod +x "$WORK/bin/launchctl"
ZSH=$(command -v zsh || command -v bash)
nexus_secret() { secret nexus nexus-deployment-credentials password "$VALUE"; }
setup_local_file() {
  VALUE=$1 BEFORE=nexus_secret run "$2" bash "$T/k3s/registry-credentials.sh" --setup-local
  rc_is "$2" 0 || return 1
  run "$2-read" "$ZSH" -c 'source "$1"; printf %s "$NEXUS_PASSWORD"' _ "$HOME/nexus-env.sh"
  got "$WORK/$2-read.stdout" "$1" && state_got "$2-read" launchctl/NEXUS_PASSWORD "$1" && state_got "$2-read" launchctl/NEXUS_USERNAME deployment
}
all_odd "setup-local: the file gives back exactly the password" setup_local_file
{ echo "$nexus_vars"; fn "$T/k3s/nexus.sh" write_local_env_file; echo write_local_env_file; } | piece nexus-file
nexus_file() {
  VALUE=$1 BEFORE=nexus_secret run "$2" bash "$WORK/nexus-file.sh"
  rc_is "$2" 0 || return 1
  run "$2-read" "$ZSH" "$FAKE/secrets.plain/nexus-env.sh"
  state_got "$2-read" launchctl/NEXUS_PASSWORD "$1" && state_got "$2-read" launchctl/NEXUS_USERNAME deployment
}
all_odd "nexus: the local file gives back exactly the password" nexus_file

# Kafka: the password that a run keeps, from the live Secret or from the file.
kafka_live() { secret kafka app1-kafka-password password "$VALUE"; }
kafka_keeps() {
  state_got "$2" secrets/kafka/app1-kafka-password/password "$1" && state_got "$2" secrets/default/app1-kafka/KAFKA_PASSWORD "$1" &&
    yaml_is "$FAKE/secrets.plain/app1-kafka.secret.yaml" .stringData.password "$1"
}
kafka_from_secret() { VALUE=$1 BEFORE=kafka_live run "$2" bash "$WORK/kafka.sh" provision_credentials app1; kafka_keeps "$@"; }
all_odd "kafka: keeps exactly the password of the live Secret" kafka_from_secret
kafka_from_file() {
  { printf 'kind: Secret\nmetadata: {name: other}\nstringData: {password: x}\n---\nkind: Secret\nmetadata: {name: app1-kafka-password}\nstringData:\n  password: '
    printf '%s' "$1" | jq -Rs .; } >"$FAKE/secrets.plain/app1-kafka.secret.yaml"
  run "$2" bash "$WORK/kafka.sh" provision_credentials app1; kafka_keeps "$@"
}
all_odd "kafka: keeps exactly the password of the file" kafka_from_file
rm "$FAKE/secrets.plain/app1-kafka.secret.yaml"

{ echo 'NAMESPACE_HARBOR=harbor NODE_PULL_SECRET=harbor-node-pull HARBOR_PRIVATE_PROJECT_NAMES=(p1)'; printf 'REPO_ROOT=%q\n' "$WORK/root"
  fn "$T/k3s/harbor.sh" store_node_pull_secret; echo 'provision::without_xtrace store_node_pull_secret "$1" "$2" || true'; } | piece node-pull
node_pull() { run "$2" bash "$WORK/node-pull.sh" 'robot$node "1"' "$1"
  state_got "$2" secrets/harbor/harbor-node-pull/password "$1" && state_got "$2" secrets/harbor/harbor-node-pull/username 'robot$node "1"'; }
all_odd "harbor: the nodes' Secret has exactly the robot's password" node_pull
rm "$FAKE/secrets.plain/harbor-node-pull.yaml"

{ echo 'grafana_values=$STUB_STATE/values.yaml GRAFANA_IMAGE_TAG=1'
  awk '/admin_password_yaml|^  cat > "\$grafana_values" <<EOF/ { on = 1 } on && /^image:/ { print "EOF"; exit } on { print }' "$T/k3s/observability.sh"
  echo ': "the trace is back"'; } | piece grafana-values
grafana_values() { GRAFANA_ADMIN_PASSWORD=$1 run "$2" bash "$WORK/grafana-values.sh"; yaml_is "$WORK/$2.state/values.yaml" .adminPassword "$1"; }
all_odd "observability: Helm gets exactly the Grafana password" grafana_values
GRAFANA_ADMIN_PASSWORD=$ADMIN_PW both grafana-values bash "$WORK/grafana-values.sh"
check "grafana-values-x: the trace comes back" traced grafana-values-x 'the trace is back'

# Generated passwords: one of digits only is still a string (kubectl refuses a number).
DIGITS=01234567890123456789012345678901
{ echo 'NAMESPACE_SCYLLA=scylla SCYLLA_POD=scylla-0 SUPERUSER_SECRET=scylla-superuser SCYLLA_CLUSTER_NAME=scylla SCYLLA_MEMBERS=1 SCYLLA_RF=1 SCYLLA_DC=dc1'
  echo 'CONTACT_POINTS=scylla-client.scylla:9042; require_cluster() { :; }'
  fn "$T/k3s/scylla.sh" superuser_pass has_superuser_pass cqlsh_stdin cql cql_private ensure_superuser_secret provision_credentials; echo 'echo $$ >"$STUB_STATE/pid"; provision_credentials "$1"'; } | piece scylla-app
app_file="$FAKE/secrets.plain/app1-cassandra.secret.yaml"
BEFORE=cql_secret
both scylla-app bash "$WORK/scylla-app.sh" app1
each scylla-app "the application's Secret has the role's password" state_got secrets/default/app1-cassandra/CASSANDRA_PASSWORD "$rotated"
each scylla-app "the role gets it" state_has cql.log "ALTER ROLE app1 WITH PASSWORD = '$rotated';"
STUB_RAND=$DIGITS run scylla-digits bash "$WORK/scylla-app.sh" app1
check "scylla-digits: the Secret is written" state_got scylla-digits secrets/default/app1-cassandra/CASSANDRA_PASSWORD "$DIGITS"
check "scylla-digits: the file has a string" yaml_is "$app_file" .stringData.CASSANDRA_PASSWORD "$DIGITS"
unset BEFORE
{ echo 'NAMESPACE_MYSQL=mysql MYSQL_CLUSTER_NAME=mysql-cluster; get_mysql_host() { echo mysql.fake; }; live_mysql_pod() { echo pod-0; }'
  echo 'mysql_root() { local sql; sql=$(cat); printf "%s\n" "$sql" >>"$STUB_STATE/mysql.sql"; [[ $sql != *"ALTER USER"* || -z ${STUB_MEANWHILE:-} ]] || bash "$STUB_MEANWHILE"; [[ -z ${STUB_SQL_FAILS:-} ]]; }'
  fn "$T/k3s/mysql.sh" provision_credentials; echo 'echo $$ >"$STUB_STATE/pid"; provision_credentials "$1"'; } | piece mysql-app
mysql_root_secret() { secret mysql mysql-cluster-secrets root LEAKroot; }
BEFORE=mysql_root_secret
both mysql-app bash "$WORK/mysql-app.sh" app1
each mysql-app "the application's Secret has the user's password" state_got secrets/default/app1-db/MYSQL_PASSWORD "$STUB_RAND"
each mysql-app "the user gets it" state_has mysql.sql "ALTER USER 'app1'@'%' IDENTIFIED BY '$STUB_RAND';"
STUB_RAND=$DIGITS run mysql-digits bash "$WORK/mysql-app.sh" 0123
check "mysql-digits: the Secret has the password" state_got mysql-digits secrets/default/0123-db/MYSQL_PASSWORD "$DIGITS"
check "mysql-digits: and the user" state_got mysql-digits secrets/default/0123-db/MYSQL_USERNAME 0123
unset BEFORE
STUB_RAND=$DIGITS STUB_NEXUS_USERS='[]' run awg-digits bash "$WORK/awg.sh"
check "awg-digits: the file has a string" yaml_is "$FAKE/secrets.plain/awg.secret.yaml" .stringData.password "$DIGITS"

# Grafana: its CLI gets the password on stdin; the command for the operator does the same.
cat >"$WORK/bin/grafana" <<'SH'
#!/bin/bash
# Stand-in for the CLI in the pod: reset-admin-password from stdin (the first line) or from its last argument.
printf 'grafana %s\n' "$*" >>"$STUB_LOG"
[[ -z ${STUB_GRAFANA_FAILS:-} ]] || exit 1
case "$*" in
  "cli "*"admin reset-admin-password --password-from-stdin") IFS= read -r pw ;;
  "cli "*"admin reset-admin-password "*) pw=${!#} ;;
  *) exit 1 ;;
esac
printf '%s' "$pw" >"$STUB_STATE/grafana.password"
SH
cat >"$WORK/bin/wget" <<'SH'
#!/bin/bash
# Stand-in for the pod's wget: Grafana answers 200 once it has the password.
if [[ -f $STUB_STATE/grafana.password ]]; then echo '{"login":"admin"}'; else echo 'wget: server returned error: HTTP/1.1 401 Unauthorized' >&2; exit 1; fi
SH
chmod +x "$WORK/bin/grafana" "$WORK/bin/wget"
{ echo 'NAMESPACE_OBSERVABILITY=observability; provision::grafana_pod() { echo pod-0; }'; fn "$T/k3s/observability.sh" ensure_grafana_admin_login; echo ensure_grafana_admin_login; } | piece grafana-login
export GF_SECURITY_ADMIN_USER=admin GF_SECURITY_ADMIN_PASSWORD=$ADMIN_PW   # the environment of the pod
both grafana-login bash "$WORK/grafana-login.sh"
each grafana-login "Grafana gets the password" state_got grafana.password "$ADMIN_PW"
each grafana-login "says that it is reset" out_has "admin password reset"
STUB_GRAFANA_FAILS=1 run grafana-fails bash "$WORK/grafana-login.sh"
by_hand=$(sed -n 's/^.*\(kubectl -n .* exec deploy.*\)$/\1/p' "$WORK/grafana-fails.out")
run grafana-by-hand bash -c "${by_hand:-exit 9}"
check "grafana-by-hand: the command works" state_got grafana-by-hand grafana.password "$ADMIN_PW"
check "grafana-by-hand: no secret in an argument" no_secret "$WORK/grafana-by-hand.args"
unset GF_SECURITY_ADMIN_USER GF_SECURITY_ADMIN_PASSWORD

# --- e. failures ------------------------------------------------------------------------------------------------
# Scylla's superuser: whatever fails, somebody can still log in, with the default password or with the Secret's. A
# Secret that is there stays, and a run that finds one whose password does not work yet finishes the change.
default_password() { echo cassandra >"$STUB_STATE/cql.live"; }
can_log_in() { local live s="$WORK/$1.state"; live=$(cat "$s/cql.late" 2>/dev/null || cat "$s/cql.live"); s="$s/secrets/scylla/scylla-superuser/password"
  [[ $live == cassandra || ( -f $s && $live == "$(cat "$s")" ) ]]; }
asked_only() { [[ -s "$WORK/$1.state/cql.log" ]] && ! grep -qv '^SELECT ' "$WORK/$1.state/cql.log"; }   # no change in Scylla
unchanged() { [[ ! -e "$WORK/$1.state/cql.log" ]] || asked_only "$1"; }
BEFORE=default_password
run rotate-live bash "$WORK/rotate.sh"
check "rotate-live: ends well, and the Secret's password works" can_log_in rotate-live
check "rotate-live: it is not the default one" state_got rotate-live cql.live "$rotated"$'\n'
STUB_CREATE_FAILS=1 run rotate-nosecret bash -x "$WORK/rotate.sh"
STUB_CQL_REFUSES='ALTER ROLE*' run rotate-refused bash -x "$WORK/rotate.sh"
STUB_CQL_LOST='ALTER ROLE*' run rotate-lost bash -x "$WORK/rotate.sh"
STUB_CQL_DOWN='ALTER ROLE*' run rotate-down bash -x "$WORK/rotate.sh"
STUB_CQL_LATE='ALTER ROLE*' run rotate-late bash -x "$WORK/rotate.sh"
for t in nosecret refused lost late; do check "rotate-$t: somebody can log in" can_log_in "rotate-$t"; done
for t in nosecret refused down late; do check "rotate-$t: the run fails" rc_is "rotate-$t" 1; done
for t in nosecret refused lost down late; do check "rotate-$t: no secret in the output" no_secret "$WORK/rotate-$t.out"; done
check "rotate-nosecret: says that the password is unchanged" out_has rotate-nosecret "it is still the default one"
check "rotate-lost: a change that arrived counts" rc_is rotate-lost 0
for t in refused down late; do
  check "rotate-$t: the Secret stays" state_got "rotate-$t" secrets/scylla/scylla-superuser/password "$rotated"
  check "rotate-$t: says that a re-run finishes it" out_has "rotate-$t" "Keep the Secret: a re-run finishes the change"
done
# A Secret that is there, from a run that did not finish or made by an operator, with the default password still in place.
unfinished() { default_password; cql_secret; }
BEFORE=unfinished both rotate-again bash "$WORK/rotate.sh"
each rotate-again "cassandra gets the Secret's password" state_got cql.live "$CQL_PW"$'\n'
each rotate-again "the Secret keeps it" state_got secrets/scylla/scylla-superuser/password "$CQL_PW"
BEFORE=unfinished STUB_CQL_REFUSES='ALTER ROLE*' run rotate-again-refused bash -x "$WORK/rotate.sh"
check "rotate-again-refused: the run fails" rc_is rotate-again-refused 1
check "rotate-again-refused: the Secret stays" state_got rotate-again-refused secrets/scylla/scylla-superuser/password "$CQL_PW"
finished() { cql_secret; printf '%s\n' "$CQL_PW" >"$STUB_STATE/cql.live"; }
BEFORE=finished run rotate-done bash "$WORK/rotate.sh"
check "rotate-done: ends well" rc_is rotate-done 0
check "rotate-done: the password is tried, and nothing is changed" asked_only rotate-done
# No change when neither password works, Scylla does not answer, or the Secret's password cannot be used or read.
other_password() { cql_secret; echo LEAKthird >"$STUB_STATE/cql.live"; }
no_answer() { unfinished; : >"$STUB_STATE/cql.down"; }
break_at_end() { default_password; secret scylla scylla-superuser password "$CQL_PW"$'\n'; }
no_password() { default_password; secret scylla scylla-superuser username cassandra; }
for v in "other|other_password|neither with the password in Secret scylla/scylla-superuser nor with the default one" "noanswer|no_answer|Re-run when Scylla answers" \
    "break|break_at_end|has a line break, or a blank at an end" "nopw|no_password|has no readable password"; do
  IFS='|' read -r t f text <<<"$v"
  BEFORE=$f run "rotate-$t" bash -x "$WORK/rotate.sh"
  check "rotate-$t: the run fails" rc_is "rotate-$t" 1
  check "rotate-$t: says why" out_has "rotate-$t" "$text"
  check "rotate-$t: nothing is changed in Scylla" unchanged "rotate-$t"
  check "rotate-$t: the Secret is not touched" args_havent "rotate-$t" "scylla-superuser --"
  check "rotate-$t: no secret in the output" no_secret "$WORK/rotate-$t.out"
done
check "rotate: no run deletes the Secret" bash -c '! grep -q "delete secret" "$@"' _ "$WORK"/rotate*.args
# A line break at the end of the superuser's password is refused, as one in the middle is.
cql_break() { secret scylla scylla-superuser password "$CQL_PW"$'\n'; }
BEFORE=cql_break run cql-break bash "$WORK/cql.sh" "$statement"
check "cql-break: refused" bash -c '[[ "$1" != 0 ]]' _ "$(cat "$WORK/cql-break.rc")"
check "cql-break: cqlsh is not started" test ! -e "$WORK/cql-break.state/cql.statement"
# The application's role.
others() { find "$FAKE" -name '*.new' -o -name '.app1*'; }   # what a run has beside the secret file
BEFORE=cql_secret
rm -f "$app_file"
STUB_CQL_REFUSES='ALTER ROLE app1*' run app-refused bash -x "$WORK/scylla-app.sh" app1
check "app-refused: the run fails" rc_is app-refused 1
check "app-refused: says what failed" out_has app-refused "Failed to set the password of role 'app1'"
check "app-refused: no file is written" test ! -e "$app_file"
check "app-refused: no Secret is written" test ! -e "$WORK/app-refused.state/secrets/default"
check "app-refused: no secret in the output" no_secret "$WORK/app-refused.out"
# What can fail without Scylla is done before anything is changed there, and the password of a role that exists
# is the last change: whatever fails before it, the old password works, and a failure after it says so.
old_app_secret() { cql_secret; secret default app1-cassandra CASSANDRA_PASSWORD LEAKold; }
BEFORE=old_app_secret
for v in "norole|CREATE ROLE*" "nokeyspace|CREATE KEYSPACE*" "nogrant|GRANT*" "nopassword|ALTER ROLE app1*" "nons|"; do
  t=${v%%|*} ns=""; [[ $t != nons ]] || ns=1
  echo 'the old file' >"$app_file"
  STUB_CQL_REFUSES=${v#*|} STUB_NS_FAILS=$ns run "app-$t" bash -x "$WORK/scylla-app.sh" app1
  check "app-$t: the run fails" rc_is "app-$t" 1
  check "app-$t: the file is as it was" got "$app_file" $'the old file\n'
  check "app-$t: the Secret is as it was" state_got "app-$t" secrets/default/app1-cassandra/CASSANDRA_PASSWORD LEAKold
done
for t in norole nokeyspace nogrant; do
  check "app-$t: the role keeps its password" hasnt "$WORK/app-$t.state/cql.log" "ALTER ROLE app1"
  check "app-$t: says so" out_has "app-$t" "The password of a role that existed is as it was"
done
check "app-nons: nothing is changed in Scylla" unchanged app-nons
mv "$FAKE/secrets.plain" "$WORK/plain.kept"; : >"$FAKE/secrets.plain"   # a folder that cannot be written
run app-nofile bash -x "$WORK/scylla-app.sh" app1
rm "$FAKE/secrets.plain"; mv "$WORK/plain.kept" "$FAKE/secrets.plain"
mv "$app_file" "$WORK/app.kept"; mkdir "$app_file"   # the file itself cannot be written
run app-badfile bash -x "$WORK/scylla-app.sh" app1
rm -r "$app_file"; mv "$WORK/app.kept" "$app_file"
for t in nofile badfile; do
  check "app-$t: the run fails" rc_is "app-$t" 1
  check "app-$t: nothing is changed in Scylla" unchanged "app-$t"
  check "app-$t: says so" out_has "app-$t" "nothing was changed for role 'app1' in Scylla"
done
chmod 640 "$app_file"
STUB_APPLY_FAILS=1 run app-noapply bash -x "$WORK/scylla-app.sh" app1
check "app-noapply: the run fails" rc_is app-noapply 1
check "app-noapply: says that the old password is gone" out_has app-noapply "the old one no longer works. A re-run sets a new one."
check "app-noapply: the file has the new password" yaml_is "$app_file" .stringData.CASSANDRA_PASSWORD "$rotated"
check "app-noapply: the file keeps its mode" test -n "$(find "$app_file" -perm 640)"
rm "$app_file"; : >"$WORK/mode-of-a-new-file"; run app-new bash "$WORK/scylla-app.sh" app1
check "app-new: the password is the last statement" state_got app-new cql.statement "ALTER ROLE app1 WITH PASSWORD = '$rotated';"$'\n'
check "app-new: a new file has the usual mode" test "$(ls -l "$app_file" | cut -c1-10)" = "$(ls -l "$WORK/mode-of-a-new-file" | cut -c1-10)"
for t in norole nokeyspace nogrant nopassword nons nofile badfile noapply; do check "app-$t: no secret in the output" no_secret "$WORK/app-$t.out"; done
check "app: no other file is left" test -z "$(others)"
BEFORE=cql_secret
run app-cassandra bash "$WORK/scylla-app.sh" cassandra
check "app-cassandra: refused" rc_is app-cassandra 1
check "app-cassandra: before anything is changed" test ! -e "$WORK/app-cassandra.state/cql.log"
unset BEFORE

# MySQL's user of an application: what can fail without MySQL is done before the old password stops working, and a
# failure after that says so.
db_file="$FAKE/secrets.plain/app1-db.secret.yaml"
BEFORE=mysql_root_secret
echo 'the old file' >"$db_file"
STUB_SQL_FAILS=1 run db-refused bash -x "$WORK/mysql-app.sh" app1
STUB_NS_FAILS=1 run db-nons bash -x "$WORK/mysql-app.sh" app1
for t in refused nons; do
  check "db-$t: the run fails" rc_is "db-$t" 1
  check "db-$t: the file is as it was" got "$db_file" $'the old file\n'
done
check "db-nons: nothing is changed in MySQL" test ! -e "$WORK/db-nons.state/mysql.sql"
mv "$FAKE/secrets.plain" "$WORK/plain.kept"; : >"$FAKE/secrets.plain"   # a folder that cannot be written
run db-nofile bash -x "$WORK/mysql-app.sh" app1
rm "$FAKE/secrets.plain"; mv "$WORK/plain.kept" "$FAKE/secrets.plain"
check "db-nofile: the run fails" rc_is db-nofile 1
check "db-nofile: nothing is changed in MySQL" test ! -e "$WORK/db-nofile.state/mysql.sql"
check "db-nofile: says so" out_has db-nofile "nothing was changed in MySQL"
mv "$db_file" "$WORK/db.kept"; mkdir "$db_file"   # the file itself cannot be written
run db-badfile bash -x "$WORK/mysql-app.sh" app1
rm -r "$db_file"; mv "$WORK/db.kept" "$db_file"
check "db-badfile: the run fails" rc_is db-badfile 1
check "db-badfile: nothing is changed in MySQL" test ! -e "$WORK/db-badfile.state/mysql.sql"
chmod 640 "$db_file"
STUB_APPLY_FAILS=1 run db-noapply bash -x "$WORK/mysql-app.sh" app1
check "db-noapply: the run fails" rc_is db-noapply 1
check "db-noapply: says that the old password is gone" out_has db-noapply "the old one no longer works. A re-run sets a new one."
check "db-noapply: the file has the new password" yaml_is "$db_file" .stringData.MYSQL_PASSWORD "$STUB_RAND"
check "db-noapply: the file keeps its mode" test -n "$(find "$db_file" -perm 640)"
rm "$db_file"; : >"$WORK/mode-of-a-new-file"; run db-new bash "$WORK/mysql-app.sh" app1
check "db-new: a new file has the usual mode" test "$(ls -l "$db_file" | cut -c1-10)" = "$(ls -l "$WORK/mode-of-a-new-file" | cut -c1-10)"
for t in refused nons nofile badfile noapply; do check "db-$t: no secret in the output" no_secret "$WORK/db-$t.out"; done
check "db: no other file is left" test -z "$(others)"
unset BEFORE

# Another run for the same application, while this one changes the password and again before it writes the Secret:
# it replaces the secret file, and a file with a fixed name beside it. This run's file is its own, only the operator
# can read it, and no *.yaml, `git add` or encrypt.sh (a plain `*`) picks it up.
other_run() { # other_run <secret file>: writes the scripts of the other run
  printf 'kind: Secret\nmetadata: {name: other, namespace: default}\nstringData: {password: LEAKother}\n' >"$WORK/other.yaml"
  printf 'cp %q %q; cp %q %q\n' "$WORK/other.yaml" "$1" "$WORK/other.yaml" "$1.new" >"$WORK/other-before.sh"
  { cat "$WORK/other-before.sh"; printf 'ls %q >"$STUB_STATE/seen"; ls -lA %q | grep " \\.app1" >"$STUB_STATE/own"\n' "$FAKE/secrets.plain" "$FAKE/secrets.plain"; } >"$WORK/other-run.sh"
  printf 'kill -TERM "$(cat "$STUB_STATE/pid")"\n' >"$WORK/other-kill.sh"
}
for v in "app|scylla-app|$app_file|cql_secret|app1-cassandra/CASSANDRA_PASSWORD|$rotated" "db|mysql-app|$db_file|mysql_root_secret|app1-db/MYSQL_PASSWORD|$STUB_RAND"; do
  IFS='|' read -r t p f before key want <<<"$v"
  other_run "$f"; rm -f "$f" "$f.new"; files=$(ls "$FAKE/secrets.plain")
  BEFORE=$before STUB_MEANWHILE="$WORK/other-run.sh" run "$t-other" bash "$WORK/$p.sh" app1
  check "$t-other: ends well" rc_is "$t-other" 0
  check "$t-other: the secret file has this run's password" yaml_is "$f" ".stringData.${key#*/}" "$want"
  check "$t-other: the Secret too" state_got "$t-other" "secrets/default/$key" "$want"
  check "$t-other: the other run's file is not touched" cmp "$f.new" "$WORK/other.yaml"
  check "$t-other: a file of its own, which only the operator can read" test "$(cut -c1-10 "$WORK/$t-other.state/own")" = -rw-------
  rm -f "$f" "$f.new"
  check "$t-other: that file is hidden from a * and from *.yaml" \
    test "$(sort "$WORK/$t-other.state/seen")" = "$( { echo "$files"; echo "${f##*/}"; echo "${f##*/}.new"; } | sort)"
  BEFORE=$before STUB_BEFORE_APPLY="$WORK/other-before.sh" run "$t-replaced" bash "$WORK/$p.sh" app1
  check "$t-replaced: ends well" rc_is "$t-replaced" 0
  check "$t-replaced: the Secret has this run's password" state_got "$t-replaced" "secrets/default/$key" "$want"
  rm -f "$f" "$f.new"
  BEFORE=$before STUB_MEANWHILE="$WORK/other-kill.sh" run "$t-killed" bash -c 'bash "$1" app1; exit $?' _ "$WORK/$p.sh"
  check "$t-killed: the run ends with the signal" rc_is "$t-killed" 143
  check "$t-killed: no file is left" test -z "$(others)$(ls "$f" 2>/dev/null)"
done

# No usable answer of `openssl rand`, empty or cut off: the run stops before it changes anything.
{ echo 'NAMESPACE_MYSQL=mysql MYSQL_CLUSTER_NAME=mysql-cluster'
  fn "$T/k3s/mysql.sh" secret_manifest apply_mysql_secret; echo 'new_cluster() { local k'
  awk '/info "Generating MySQL credentials/ { on = 1 } on { print } on && /xtrace_restore/ { exit }' "$T/k3s/mysql.sh"; echo '}; new_cluster'; } | piece mysql-new
run mysql-new bash "$WORK/mysql-new.sh"
for k in root operator monitor replication orchestrator heartbeat xtrabackup; do
  check "mysql-new: the Secret has $k" state_got mysql-new "secrets/mysql/mysql-cluster-secrets/$k" "$STUB_RAND"
done
rand_fails() { # rand_fails <tag> <piece> <file that must not be there> <argument...>
  local t=$1 p=$2 f=$3 r i=0 cut="" files; shift 3
  for r in "" LEAKcut "$STUB_RAND"; do i=$((i+1))   # nothing, a few characters, all but the last three
    [[ $r != "$STUB_RAND" ]] || cut=3
    rm -f "$app_file" "$db_file" "$FAKE"/secrets.plain/{app1-kafka.secret,awg.secret,pg-s3,pg-ro}.yaml
    files=$(ls "$FAKE/secrets.plain")
    STUB_RAND=$r STUB_RAND_CUT=$cut run "$t-$i" bash "$WORK/$p.sh" "$@"
    check "$t-$i: the run fails" rc_is "$t-$i" 1
    check "$t-$i: says why" out_has "$t-$i" "openssl rand gave no usable random value"
    check "$t-$i: nothing is changed" test ! -e "$WORK/$t-$i.state/$f"
    check "$t-$i: no Secret is written" bash -c '! grep -qE "^kubectl .*(apply|create (secret|-f))" "$1"' _ "$WORK/$t-$i.args"
    check "$t-$i: nothing is sent" bash -c '! grep -qE "^(POST|PUT|DELETE)" "$1"' _ "$WORK/$t-$i.state/http"
    check "$t-$i: no file is written" test "$(ls "$FAKE/secrets.plain")" = "$files"
    check "$t-$i: no secret in the output" no_secret "$WORK/$t-$i.out"
  done
}
BEFORE=default_password rand_fails rand-rotate rotate cql.log
default_password_app() { default_password; }
BEFORE=default_password_app rand_fails rand-scylla scylla-app cql.log app1
BEFORE=mysql_root_secret rand_fails rand-mysql mysql-app mysql.sql app1
rand_fails rand-mysql-new mysql-new none
rand_fails rand-kafka kafka none provision_credentials app1

# The same for the other scripts that make a value, and each value has the form it always had: base64 or hex, the
# characters that are taken out, the length. One that exists is kept.
long=$STUB_RAND$STUB_RAND hex=1eaf1eaf1eaf1eaf1eaf1eaf1eaf1eaf1eaf1eaf1eaf1eaf1eaf1eaf1eaf1eaf
b64_of() { local pad="==" v=${long:0:($1*4+2)/3}; v=$v${pad:0:(3-$1%3)%3}; printf '%s' "$v" | tr -d "${2:-.}" | cut -c1-"${3:-99}"; } # <bytes> [<characters taken out>] [<length>]
makes() { # makes <piece> <namespace/Secret/key> <value>...: what a run without that Secret writes, and that one with it keeps it
  local p=$1 s n=0; shift
  run "new-$p" bash "$WORK/$p.sh"; check "new-$p: ends well" rc_is "new-$p" 0
  made=("$@")
  while [[ $# -gt 0 ]]; do check "new-$p: $1 has the form it always had" state_got "new-$p" "secrets/$1" "$2"; shift 2; done
  BEFORE=kept_secrets run "kept-$p" bash "$WORK/$p.sh"; check "kept-$p: ends well" rc_is "kept-$p" 0
  for ((n=0; n<${#made[@]}; n+=2)); do check "kept-$p: ${made[n]} keeps its value" state_got "kept-$p" "secrets/${made[n]}" LEAKkept; done
  rand_fails "rand-$p" "$p" none
}
thin() { # thin <piece> <namespace/Secret/key> <value>: too few characters are left of the first random values
  rm -f "$FAKE"/secrets.plain/pg-*.yaml
  STUB_RAND_THIN=2 run "thin-$1" bash "$WORK/$1.sh"
  check "thin-$1: ends well" rc_is "thin-$1" 0
  check "thin-$1: the value has its full length" state_got "thin-$1" "secrets/$2" "$3"
  rm -f "$FAKE"/secrets.plain/pg-*.yaml
  STUB_RAND_THIN=99 run "thin-$1-stop" bash "$WORK/$1.sh"
  check "thin-$1-stop: the run fails" rc_is "thin-$1-stop" 1
  check "thin-$1-stop: says why" out_has "thin-$1-stop" "characters after 5 tries"
  check "thin-$1-stop: no Secret is written" bash -c '! grep -qE "^kubectl .*(apply|create (secret|-f))" "$1"' _ "$WORK/thin-$1-stop.args"
}
kept_secrets() { local n; for ((n=0; n<${#made[@]}; n+=2)); do IFS=/ read -r ns name key <<<"${made[n]}"; secret "$ns" "$name" "$key" LEAKkept; done; }
store() { printf 'provision::apply_secret_value %s %s %s %s\n' "$@"; }   # the step after it, as far as it matters here
{ echo 'NAMESPACE_HARBOR=harbor PRIVACY_ONLY=false; unset HARBOR_ADMIN_PASSWORD'; fn "$T/k3s/harbor.sh" resolve_admin_password
  echo 'provision::without_xtrace resolve_admin_password'; store harbor harbor-core HARBOR_ADMIN_PASSWORD HARBOR_ADMIN_PASSWORD; } | piece harbor-admin
makes harbor-admin harbor/harbor-core/HARBOR_ADMIN_PASSWORD "$(b64_of 32)"
{ echo 'NAMESPACE_OBSERVABILITY=observability; unset GRAFANA_ADMIN_PASSWORD'; fn "$T/k3s/observability.sh" resolve_grafana_admin_password
  grep '^ *resolve_grafana_admin_password ||' "$T/k3s/observability.sh"; store observability grafana admin-password GRAFANA_ADMIN_PASSWORD; } | piece grafana-admin
makes grafana-admin observability/grafana/admin-password "$(b64_of 32 '/=' 24)"
admin_line() { secret observability grafana admin-password $'LEAKline\n'; }
BEFORE=admin_line run grafana-admin-line bash "$WORK/grafana-admin.sh"
check "grafana-admin-line: a line break at the end stays" state_got grafana-admin-line secrets/observability/grafana/admin-password $'LEAKline\n'
{ echo 'NAMESPACE_OBSERVABILITY=observability UCE_GRAFANA_PG_SECRET=grafana-pg UCE_PG_RO_ROLE=grafana_ro UCE_PG_DATABASE=app; unset UCE_GRAFANA_PG_PASSWORD'
  fn "$T/k3s/observability.sh" opaque_secret_object warn_role_differs ensure_grafana_pg_readonly; grep '^ *ensure_grafana_pg_readonly ||' "$T/k3s/observability.sh"; } | piece grafana-role
makes grafana-role observability/grafana-pg/password "$(b64_of 32 '=/+' 32)"
rand_fails rand-grafana-role grafana-role exec.stdin
thin grafana-role observability/grafana-pg/password "$(b64_of 32 '=/+' 32)"
thin grafana-admin observability/grafana/admin-password "$(b64_of 32 '/=' 24)"
{ echo 'NAMESPACE_OBSERVABILITY=observability PROMETHEUS_EXPORT_SECRET=export PROMETHEUS_EXPORT_USER=grafana'
  echo 'prometheus_export_store_secret() { kubectl apply -f -; }'; fn "$T/k3s/observability.sh" prometheus_export_secret_object prometheus_export_ensure_secret
  echo 'if ! prometheus_export_ensure_secret; then exit 1; fi'; } | piece export
run new-export bash "$WORK/export.sh"
check "new-export: the password has the form it always had" state_got new-export secrets/observability/export/password "$(b64_of 48 '=/+' 40)"
rand_fails rand-export export none
thin export observability/export/password "$(b64_of 48 '=/+' 40)"
{ echo 'NAMESPACE=gpu SECRET_NAME=gpu-token'; awk '/^# --- Token/ { on = 1 } on { print } on && /^provision::xtrace_restore/ { exit }' "$T/k3s/setup-gpu-controld.sh"
  store gpu gpu-token token TOKEN; } | piece gpu-token
makes gpu-token gpu/gpu-token/token "$hex"
{ echo 'NAMESPACE_ARGOCD=argocd'; fn "$T/k3s/argocd.sh" read_webhook_secret; echo 'read_webhook_secret || exit 1'
  store argocd argocd-secret webhook.github.secret ARGOCD_WEBHOOK_SECRET; } | piece webhook
makes webhook argocd/argocd-secret/webhook.github.secret "${hex:0:40}"
{ echo 'NS=minio'; fn "$T/k3s/minio.sh" create_root_secret; sed -n '/^live_root=/,/^fi$/p' "$T/k3s/minio.sh"; } | piece minio
makes minio minio/minio-root/MINIO_ROOT_PASSWORD "$(b64_of 36 '/+=' 40)" minio/minio-root/MINIO_ROOT_USER admin-1eaf1eaf
thin minio minio/minio-root/MINIO_ROOT_PASSWORD "$(b64_of 36 '/+=' 40)"
{ echo 'NAMESPACE_SSO=sso'; fn "$T/k3s/identity.sh" read_pomerium_secrets; echo 'provision::without_xtrace read_pomerium_secrets || exit 1'
  echo 'printf "{\"kind\": \"Secret\", \"metadata\": {\"name\": \"pomerium-secrets\", \"namespace\": \"sso\"}, \"stringData\": {\"sharedSecret\": \"%s\", \"cookieSecret\": \"%s\"}}" "$POMERIUM_SHARED_SECRET" "$POMERIUM_COOKIE_SECRET" | kubectl apply -f -'; } | piece pomerium
makes pomerium sso/pomerium-secrets/sharedSecret "$(b64_of 32)" sso/pomerium-secrets/cookieSecret "$(b64_of 32)"
{ echo 'provision::_dex_config() { jq -n "{metadata: {resourceVersion: \"1\"}, data: {\"config.yaml\": \"issuer: x\\nstaticClients: []\\n\"}}"; }'
  echo 'provision::_dex_client_k8s_secret() { :; }; provision::_dex_loaded_hash() { echo h; }; provision::dex_register_client app App https://app.example.com/cb'; } | piece dex-client
rand_fails rand-dex-client dex-client none
{ echo 'NAMESPACE_POSTGRES=postgres PG_BACKUP_BUCKET=b PG_BACKUP_S3_USER=u PG_BACKUP_S3_SECRET=pg-s3 PG_BACKUP_SOPS_FILE=pg-s3.yaml'
  echo 'PG_READONLY_ROLE=ro PG_READONLY_SECRET=pg-ro PG_READONLY_SOPS_FILE=pg-ro.yaml REPO_ROOT=$ENVS_ROOT'
  fn "$T/k3s/postgres.sh" secret_manifest yaml_objects secret_in_file saved_copy only_secret ensure_generated_secret pg_backup_s3_manifest ensure_backup_s3_secret \
    pg_readonly_manifest ensure_pg_readonly_secret ensure_cluster_login_secret; } >"$WORK/pg-made"
{ cat "$WORK/pg-made"; echo 'ensure_backup_s3_secret || exit 1'; } | piece pg-s3
{ cat "$WORK/pg-made"; echo 'ensure_pg_readonly_secret || exit 1'; } | piece pg-ro
{ cat "$WORK/pg-made"; echo 'provision::without_xtrace ensure_cluster_login_secret login app || exit 1'; } | piece pg-login
rm -f "$FAKE"/secrets.plain/pg-*.yaml
makes pg-s3 postgres/pg-s3/ACCESS_SECRET_KEY "$(b64_of 48 '/+=' 40)"
makes pg-ro postgres/pg-ro/password "$(b64_of 36 '/+=' 40)"
thin pg-s3 postgres/pg-s3/ACCESS_SECRET_KEY "$(b64_of 48 '/+=' 40)"
thin pg-ro postgres/pg-ro/password "$(b64_of 36 '/+=' 40)"
makes pg-login postgres/login/password "$(b64_of 24)"
STUB_NEXUS_USERS='[]' rand_fails rand-awg awg none
rm -f "$FAKE/secrets.plain/awg.secret.yaml"; STUB_RAND_THIN=2 STUB_NEXUS_USERS='[]' run thin-awg bash "$WORK/awg.sh"
check "thin-awg: the value has its full length" yaml_is "$FAKE/secrets.plain/awg.secret.yaml" .stringData.password "$(b64_of 30 '/+=' 32)"
rm -f "$FAKE/secrets.plain/awg.secret.yaml"; STUB_RAND_THIN=99 STUB_NEXUS_USERS='[]' run thin-awg-stop bash "$WORK/awg.sh"
check "thin-awg-stop: the run fails" rc_is thin-awg-stop 1
check "thin-awg-stop: nothing is sent" bash -c '! grep -qE "^(POST|PUT|DELETE)" "$1"' _ "$WORK/thin-awg-stop.state/http"
{ echo "$nexus_vars"; fn "$T/k3s/nexus.sh" nexus_curl configure_nexus_security; grep '^configure_nexus_security' "$T/k3s/nexus.sh"; } | piece nexus-user
for c in "" LEAKcut "$STUB_RAND"; do
  cut=""; [[ $c != "$STUB_RAND" ]] || cut=3; t="rand-nexus-${#c}"
  STUB_RAND=$c STUB_RAND_CUT=$cut run "$t" bash "$WORK/nexus-user.sh"
  check "$t: the run fails" rc_is "$t" 1
  check "$t: says why" out_has "$t" "openssl rand gave no usable random value"
  check "$t: says that the user is not made" out_has "$t" "No password for the deployment user 'deployment': it is not created"
  check "$t: and it is not" bash -c '! grep -q "^POST.*/security/users" "$1"' _ "$WORK/$t.state/http"
  check "$t: no Secret is written" bash -c '! grep -qE "^kubectl .*(apply|create (secret|-f))" "$1"' _ "$WORK/$t.args"
done
# The number of bytes shows in the "=" at the end: an answer for one byte more or less has the same length.
{ echo 'openssl() { command head -c "$GIVEN" /dev/zero | base64; }'
  echo 'for n in 24 30 31 32 48; do for d in -2 -1 0 1 2; do V=kept GIVEN=$((n+d)); provision::random_base64 V $n 2>/dev/null || :; [[ $V == kept ]] || echo "$n: $GIVEN"; done; done'; } | piece bytes
run bytes bash "$WORK/bytes.sh"
check "bytes: only an answer of exactly the bytes is taken" got "$WORK/bytes.stdout" $'24: 24\n30: 30\n31: 31\n32: 32\n48: 48\n'
# A machine without openssl: base64 comes from /dev/urandom, hex is refused.
{ echo 'command() { [[ "$*" != "-v openssl" ]] || return 1; builtin command "$@"; }; openssl() { return 127; }'
  echo 'for n in 24 32 48; do provision::random_base64 V $n; W=$V; provision::random_base64 V $n; [[ $V != "$W" ]] || exit 1; echo "$n: ${#V}"; done'
  echo 'V=kept; provision::random_hex V 4 || echo "hex: refused, $V"'
  echo 'head() { builtin printf short; }; provision::random_base64 V 24 || echo "base64: refused, $V"'; } | piece no-openssl
run no-openssl bash "$WORK/no-openssl.sh"
check "no-openssl: base64 has its full length, and another value each time" has "$WORK/no-openssl.stdout" $'24: 32\n32: 44\n48: 64'
check "no-openssl: hex is refused, and the variable is left alone" has "$WORK/no-openssl.stdout" "hex: refused, kept"
check "no-openssl: a short read is refused too" has "$WORK/no-openssl.stdout" "base64: refused, kept"
check "no-openssl: and the error names what was read" out_has no-openssl "/dev/urandom (there is no openssl) gave no usable random value"

# Grafana's read-only role in PostgreSQL: a run that cannot write the Secret, and the one after it.
{ echo 'NAMESPACE_OBSERVABILITY=observability UCE_GRAFANA_PG_SECRET=grafana-pg UCE_PG_RO_ROLE=grafana_ro UCE_PG_DATABASE=app'
  fn "$T/k3s/observability.sh" opaque_secret_object warn_role_differs ensure_grafana_pg_readonly
  printf 'role_pw() { python3 -I %q "$STUB_STATE/exec.stdin" pw; }\n' "$HERE/psql-set.py"   # as psql reads it
  echo 'STUB_APPLY_FAILS=1 ensure_grafana_pg_readonly; role_pw >"$STUB_STATE/role.1"; unset UCE_GRAFANA_PG_PASSWORD'
  echo 'ensure_grafana_pg_readonly; role_pw >"$STUB_STATE/role.2"'; } | piece grafana-pg
old_role() { secret observability grafana-pg password LEAKold; }
BEFORE=old_role
UCE_GRAFANA_PG_PASSWORD=LEAKnew run grafana-pg bash "$WORK/grafana-pg.sh"
unset BEFORE
check "grafana-pg: ends well" rc_is grafana-pg 0
check "grafana-pg: the role has a password that the Secret does not have" state_got grafana-pg role.1 $'LEAKnew\n'
check "grafana-pg: says that a re-run repairs it" out_has grafana-pg "A re-run repairs this"
check "grafana-pg: the re-run gives the role the Secret's password" state_got grafana-pg role.2 $'LEAKold\n'
check "grafana-pg: which the Secret still has" state_got grafana-pg secrets/observability/grafana-pg/password LEAKold
check "grafana-pg: no secret in the output" no_secret "$WORK/grafana-pg.out"
# psql fails: a statement (all of them are one transaction), or the answer to COMMIT is lost. It says what may be.
STUB_EXEC_FAILS=1 UCE_GRAFANA_PG_PASSWORD=LEAKnew BEFORE=old_role run grafana-pg-psql bash -x "$WORK/grafana-pg.sh"
check "grafana-pg-psql: says that the role may differ, and what repairs it" out_has grafana-pg-psql "A re-run repairs this"
check "grafana-pg-psql: the Secret stays" state_got grafana-pg-psql secrets/observability/grafana-pg/password LEAKold
check "grafana-pg-psql: no secret in the output" no_secret "$WORK/grafana-pg-psql.out"
check "grafana-pg-psql: every statement is in one transaction" \
  test "$(grep -oE '^(BEGIN|COMMIT|SELECT|ALTER|GRANT|.gexec)' "$WORK/grafana-pg-psql.state/exec.stdin" | uniq | tr '\n' ' ')" = 'BEGIN SELECT \gexec ALTER GRANT ALTER COMMIT '
# The role's password is the one of the Secret, whatever characters it has.
{ sed '/^STUB_APPLY_FAILS=1/,$d' "$WORK/grafana-pg.sh"; echo 'ensure_grafana_pg_readonly; role_pw >"$STUB_STATE/role"'; } >"$WORK/grafana-pg-odd.sh"
i=0
for v in "$PG_PW" 'LEAK\' "LEAK\\'" "LEAK''\\x41\\101\\n" "LEAK:'pw' ; \\q" 'LEAKplain'; do i=$((i+1))
  UCE_GRAFANA_PG_PASSWORD=$v run "pg-odd-$i" bash "$WORK/grafana-pg-odd.sh"
  check "pg-odd-$i: ends well" rc_is "pg-odd-$i" 0
  check "pg-odd-$i: the role gets exactly the password" state_got "pg-odd-$i" role "$v"$'\n'
  check "pg-odd-$i: and so does the Secret" state_got "pg-odd-$i" secrets/observability/grafana-pg/password "$v"
  check "pg-odd-$i: no secret in an argument" no_secret "$WORK/pg-odd-$i.args"
done

# The API server refuses a Secret, and its error shows the patch: none of that is shown, and the message names
# the Secret and the file. An error of sops is one of sops, and is shown.
printf '#!/bin/bash\n[[ -z ${STUB_SOPS_FAILS:-} ]] || { echo "no key could decrypt the data" >&2; exit 1; }\ncat "${!#}"\n' >"$WORK/bin/sops"; chmod +x "$WORK/bin/sops"
mkdir -p "$FAKE/secrets.sops"
printf 'kind: Secret\nmetadata: {name: sec-1, namespace: vpn}\nstringData: {key: LEAKvalue}\n' | tee "$FAKE/secrets.sops/wireguard.yaml" >"$FAKE/secrets.plain/wireguard.yaml"
{ echo 'SOPS_FILE=$ENVS_ROOT/fake/secrets.sops/wireguard.yaml SECRET_FILE=wireguard.yaml'
  grep -E 'SOPS_FILE.*(kubectl apply|Secrets awg)|^(sops|provision::apply_sops).*"\$SOPS_FILE"' "$T/k3s/amneziawg.sh" | head -1; echo 'echo applied'; } | piece apply-amneziawg
{ echo 'NAMESPACE_WG=vpn'; fn "$T/k3s/wireguard.sh" do_apply_secrets; echo 'do_apply_secrets; echo applied'; } | piece apply-wireguard
{ echo 'PLAIN=$ENVS_ROOT/fake/secrets.plain/wireguard.yaml NS=vpn TO_SECRET=sec-1 TO_ENV=fake; kto() { kubectl "$@"; }'
  awk '/^ *kto apply -f "\$PLAIN"/ { on = 1 } on { print } on && /exit 1; }/ { exit }' "$T/k3s/grafana-remote-prometheus.sh"; echo 'echo applied'; } | piece apply-grafana
{ echo 'SRC_ENV=old DST_ENV=fake PLAN=$1; confirm() { :; }; ks() { kubectl "$@"; }; kd() { kubectl "$@"; }'
  grep '^pj*() ' "$T/migrate-apps.sh"; echo 'die() { err "$@"; exit 1; }'; fn "$T/migrate-apps.sh" same_secret_data phase_secrets; echo 'phase_secrets; echo applied'; } | piece apply-migrate
printf 'secrets:\n  - {from: nexus, to: app, names: [nexus-deployment-credentials, nexus-admin-credentials]}\n' >"$WORK/plan-copy.yaml"
printf 'secretRewrites:\n  - {namespace: nexus, secret: nexus-admin-credentials, key: username, value: LEAKrewritten}\n' >"$WORK/plan-rewrite.yaml"
apply_ok() { run "$1" bash "$WORK/$2.sh" ${3:-}; check "$1: applied" out_has "$1" applied; check "$1: $4" state_got "$1" "$5" "$6"; }
refused() { # refused <tag> <piece> <argument> <text...>
  local t=$1 p=$2 a=$3 w; shift 3
  STUB_APPLY_FAILS=1 run "$t" bash "$WORK/$p.sh" $a
  check "$t: the run fails" rc_is "$t" 1
  check "$t: nothing of the Secret is shown" no_secret "$WORK/$t.out"
  check "$t: the API server was asked" grep -qE '^kubectl .*(apply|patch)' "$WORK/$t.args"
  for w in "$@"; do check "$t: names $w" out_has "$t" "$w"; done
}
sops_fails() { # sops_fails <tag> <piece>
  STUB_SOPS_FAILS=1 run "$1" bash "$WORK/$2.sh"
  check "$1: the run fails" rc_is "$1" 1
  check "$1: sops's error is shown" out_has "$1" "no key could decrypt the data"
  check "$1: and not taken for one of kubectl" out_has "$1" "Could not decrypt"
}
apply_ok awg-apply apply-amneziawg "" "the Secret is there" secrets/vpn/sec-1/key LEAKvalue
refused awg-refused apply-amneziawg "" awg-server awg-nexus-reader secrets.sops/wireguard.yaml
sops_fails awg-sops apply-amneziawg
apply_ok wg-apply apply-wireguard "" "the Secret is there" secrets/vpn/sec-1/key LEAKvalue
refused wg-refused apply-wireguard "" wg-portal-secrets secrets.sops/wireguard.yaml
sops_fails wg-sops apply-wireguard
rm -r "$FAKE/secrets.sops" "$WORK/bin/sops"
apply_ok wg-plain apply-wireguard "" "the Secret is there" secrets/vpn/sec-1/key LEAKvalue
refused wg-plain-refused apply-wireguard "" wg-portal-secrets secrets.plain/wireguard.yaml
apply_ok gf-apply apply-grafana "" "the Secret is there" secrets/vpn/sec-1/key LEAKvalue
refused gf-refused apply-grafana "" "Secret vpn/sec-1"
apply_ok migrate-copy apply-migrate "$WORK/plan-copy.yaml" "the Secret is copied" secrets/app/nexus-deployment-credentials/password "$NEXUS_PW"
refused migrate-copy-refused apply-migrate "$WORK/plan-copy.yaml" app/nexus-deployment-credentials app/nexus-admin-credentials
apply_ok migrate-rewrite apply-migrate "$WORK/plan-rewrite.yaml" "the value is rewritten" secrets/nexus/nexus-admin-credentials/username LEAKrewritten
refused migrate-rewrite-refused apply-migrate "$WORK/plan-rewrite.yaml" nexus/nexus-admin-credentials
rm "$FAKE/secrets.plain/wireguard.yaml"

# sops/apply.sh: the comparison with secrets.plain, and a dry run.
printf '#!/bin/bash\ncat "${!#}"\n' >"$WORK/bin/sops"; chmod +x "$WORK/bin/sops"   # "encrypted" is the same as plain here
SOPS="$FAKE/secrets.sops"; mkdir -p "$SOPS"
doc() { printf 'apiVersion: v1\nkind: Secret\nmetadata: {name: %s}\n%s: {k: "%s"}\n' "$1" "$2" "$3"; }
b64() { printf '%s' "$1" | base64 | tr -d '\n'; }
both_files() { doc "$1" "$2" "$3" >"$FAKE/secrets.plain/drift-$1.yaml"; doc "$1" "$4" "$5" >"$SOPS/drift-$1.yaml"; } # <name> <plain> <encrypted>
both_files same stringData LEAKsame data "$(b64 LEAKsame)"
both_files wrapped data "$(b64 LEAKwrapped)" data "$(b64 LEAKwrapped)\n"
both_files other stringData LEAKone stringData LEAKtwo
both_files bad data 'LEAK not base64!' data 'LEAK other, not base64!'
both_files plainbad data 'LEAK%%%' stringData LEAKgood
both_files sopsbad stringData LEAKgood data 'LEAK%%%'
# A key in both: Kubernetes takes the value under stringData.
for f in covered hidden; do both_files $f stringData LEAKnew stringData LEAKnew; done
printf 'data: {k: "%s"}\n' "$(b64 LEAKold)" >>"$FAKE/secrets.plain/drift-covered.yaml"
for d in "$FAKE/secrets.plain" "$SOPS"; do printf 'data: {k: "%s"}\n' "$(b64 LEAKold)" >>"$d/drift-hidden.yaml"; done
sed -i.bak s/LEAKnew/LEAKnewer/ "$FAKE/secrets.plain/drift-hidden.yaml"; rm "$FAKE/secrets.plain/drift-hidden.yaml.bak"
listed() { # listed <tag> <file>: under which warning the file is
  awk -v f="$2" '/^WARNING/ { w = $0 } index($0, f) && /^ / { print w; n++ } END { if (!n) print "none" }' "$WORK/$1.stderr"; }
both apply bash "$T/sops/apply.sh" fake
for t in apply apply-x; do
  for f in same wrapped covered; do check "$t: $f: no warning" test "$(listed $t "drift-$f.yaml")" = none; done
  for f in other hidden; do check "$t: $f: the values differ" bash -c '[[ "$1" == *"values differ"* ]]' _ "$(listed $t "drift-$f.yaml")"; done
  for f in bad plainbad sopsbad; do
    check "$t: $f: could not be compared" bash -c '[[ "$1" == *"could not be compared"* ]]' _ "$(listed $t "drift-$f.yaml")"
  done
  check "$t: names the copy that is bad" out_has $t "drift-sopsbad.yaml (the encrypted one)"
  check "$t: says that the secrets are applied" out_has $t "Secrets applied from"
done
STUB_APPLY_WARNS='LEAKsomething' both apply-warns bash "$T/sops/apply.sh" fake
each apply-warns "says that the secrets are applied" out_has "can hold the secrets. The secrets are applied."
for a in "" --plain; do
  t=dry$a
  STUB_APPLY_WARNS='LEAKsomething' both $t bash "$T/sops/apply.sh" --dry-run $a fake
  each $t "does not say that secrets are applied" out_hasnt "The secrets are applied"
  each $t "nor at the end" out_hasnt "Secrets applied"
  check "$t: nor at the start" out_hasnt $t "Applying"   # the trace has the word, in an assignment
  each $t "says that nothing was applied" out_has "Dry run: nothing was applied"
done
rm -r "$SOPS" "$FAKE"/secrets.plain/drift-* "$WORK/bin/sops"

# tests/no-network.sh: no proxy variable, in either spelling, leads out.
run no-network env HTTP_PROXY=x http_proxy=x HTTPS_PROXY=x https_proxy=x ALL_PROXY=x all_proxy=x NO_PROXY='*' no_proxy='*' bash -c '
  source "$1"; for v in HTTP HTTPS ALL NO; do for n in "${v}_PROXY" "$(tr A-Z a-z <<<"${v}_PROXY")"; do echo "$n=${!n:-}"; done; done' _ "$REPO/tests/no-network.sh"
closed=http://127.0.0.1:9
for n in HTTP_PROXY http_proxy HTTPS_PROXY https_proxy ALL_PROXY all_proxy; do check "no-network: $n" grep -qxF "$n=$closed" "$WORK/no-network.stdout"; done
for n in NO_PROXY no_proxy; do check "no-network: $n is empty" grep -qxF "$n=" "$WORK/no-network.stdout"; done

# A line break at the end of a password: it goes to gh as it is, and the run says that gh takes it off.
lines() { secret harbor harbor-robot-runner password $'LEAKline1\n'; secret nexus nexus-deployment-credentials password $'LEAKline2\n'; }
BEFORE=lines both registry-line bash "$T/k3s/registry-credentials.sh" fake app
BEFORE=lines both orgsecrets-line bash "$T/k3s/provision-org-secrets.sh" fake
for n in HARBOR NEXUS; do
  i=1; [[ $n == HARBOR ]] || i=2
  each registry-line "$n: gh gets the value of the Secret" state_got "gh/fake-org/app/${n}_PASSWORD" "LEAKline$i"$'\n'
  each registry-line "$n: says that gh takes the line break off" out_has "GitHub secret ${n}_PASSWORD: the value ends in a line break"
  each orgsecrets-line "$n: gh gets the value of the Secret" state_got "gh/fake-org/${n}_PASSWORD_FAKE" "LEAKline$i"$'\n'
  each orgsecrets-line "$n: says that gh takes the line break off" out_has "GitHub secret ${n}_PASSWORD_FAKE: the value ends in a line break"
done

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
