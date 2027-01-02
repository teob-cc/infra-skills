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
export STUB_AUTHKEY='tskey-auth-LEAKkey-1' STUB_RAND='LEAKrand/Gen+1='
openssl genrsa -out "$WORK/key.pem" 2048 2>/dev/null; openssl rsa -in "$WORK/key.pem" -pubout -out "$WORK/key.pub" 2>/dev/null

ENVS="$WORK/repo/envs"; SHARED="$ENVS/shared/secrets.plain"; FAKE="$ENVS/fake"
mkdir -p "$SHARED" "$FAKE/secrets.plain" "$FAKE/gpu-worker"
git init -q "$WORK/repo"; echo 'secrets.plain/' >"$WORK/repo/.gitignore"
printf 'HOSTNAME=fake.example.com\nEXTERNAL_IP=192.0.2.10\nVLAN_IP=198.51.100.1/24\nACME_EMAIL=ops@example.com\n' >"$FAKE/env.properties"
printf 'HOSTNAME=gpu.example.com\nEXTERNAL_IP=192.0.2.11\nVLAN_IP=198.51.100.2/24\n' >"$FAKE/gpu-worker/env.properties"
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
SECRETS='LEAK|TEVBS|eyJhbGci|PRIVATE KEY'   # the marker, the marker in base64, a GitHub JWT, a PEM key
no_secret() { ! grep -qE -- "$SECRETS" "$1"; }
rc_is() { [[ "$(cat "$WORK/$1.rc")" == "$2" ]]; }
has_trace() { grep -q '^+* ' "$1"; }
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
