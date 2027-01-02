#!/usr/bin/env bash
# Checks tools/k3s/argocd.sh and the Dex client registration it uses, without a cluster: kubectl,
# helm and curl are stand-ins (stubs/), the environment is a fake (envs/).
#
#   1. provision::dex_register_client: the secret in Dex's config wins, is returned and copied to the
#      Kubernetes Secret, without a warning; a client without one gets the Secret's value and the
#      warning; a new client is added (yq is the real one); nothing is written after a failed read, a
#      tool that failed, or over a configuration that is not Dex's; a rejected or lost write is an
#      error; each object is written at most once per attempt; a change by something else in between
#      is kept, a Kubernetes Secret it replaced too; a secret that a shell variable cannot hold is
#      refused, and so is a change that YAML anchors would carry to another client, and a configuration
#      that loses values when it is read or that Helm reads differently (merge keys, a key given twice, a
#      secret or a key that is not text, a public that is not true or false); Dex is restarted
#      exactly when it does not run the configuration that is there, also when that changes or is put
#      back while the script waits for Dex, and then after a run that ended early too; no secret in
#      arguments, in the xtrace output, in the message about a failed write or in a file left behind;
#      when kubectl fails, the messages leave open whether the change was made; a change of the GitHub
#      orgs takes back the note of what Dex runs, and without that note a run with nothing to change
#      restarts Dex;
#   2. argocd.sh runs end to end while the old pods are still around; a rollout that never finishes,
#      a server with zero replicas, a rejected write, or an argocd-secret with another client secret
#      than Dex, to the byte, fails the run, and so does one that cannot be compared, which is not
#      called another secret; a Dex that is not ready is only a warning, repeated in the last lines
#      (also by harbor.sh);
#   3. the Helm values have no key the chart does not know; the repo server keeps its git settings;
#      secrets with quotes and backslashes reach the values as they are;
#   4. lint: no script selects Dex pods by a label the Dex chart does not set; no yq call uses `empty`,
#      which only jq has;
#   5. identity.sh counts the ready cert-manager pods as one number, also when none is ready, and does
#      not call a Dex with zero replicas ready; its wait and its quick checks take no pod without container
#      statuses for ready, and a failed read is no count;
#   6. argocd.sh, harbor.sh and identity.sh: a read that fails (timeout, forbidden) stops the run, which
#      names the object, before anything is replaced, generated or installed; "not found" and an object
#      that is there do what they did; under bash -x no password, client secret, webhook secret or private
#      key is in the output or in an argument; a Dex that cannot be restarted ends identity.sh; a Secret
#      without the wanted key, a Helm record without a status and a list of robots that cannot be read are
#      no "not found"; a producer that prints a Secret and fails applies nothing; messages do not quote
#      what kubectl, Helm or Harbor repeat of the submitted values; the new GitHub orgs count only when
#      the live ConfigMap and the running Dex have them; GitHub's tokens are in no argument.
# Usage: tests/argocd/run.sh   (needs yq, jq; one check of 4 needs the real helm, skipped without it)
# shellcheck disable=SC2016
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
REPO="$(cd "$HERE/../.." && pwd)"
# shellcheck source=tests/no-network.sh
source "$REPO/tests/no-network.sh"
HELM=$(command -v helm || true)
WORK=$(mktemp -d); trap 'rm -rf "$WORK"' EXIT
mkdir -p "$WORK/home"
export HOME="$WORK/home" PATH="$HERE/stubs:$PATH" KUBECONFIG=/dev/null
fails=0
check() { local name=$1; shift; if "$@" >/dev/null 2>&1; then echo "ok    $name"; else echo "FAIL  $name"; fails=$((fails+1)); fi; }

fresh() { # fresh <name>: Dex knows client argocd (with a secret) and client bare (without one)
  export STUB_STATE="$WORK/$1" STUB_LOG="$WORK/$1.log" INFRA_ENVS_ROOT="$WORK/$1-envs"
  mkdir -p "$STUB_STATE/secrets"; : >"$STUB_LOG"; : >"$STUB_LOG.applied"
  cp -R "$HERE/envs" "$INFRA_ENVS_ROOT"
  mkdir -p "$INFRA_ENVS_ROOT/shared/secrets.plain" "$INFRA_ENVS_ROOT/fake/secrets.plain"
  cat >"$INFRA_ENVS_ROOT/shared/secrets.plain/github-app-credentials.yaml" <<'Y'
kind: Secret
metadata: {name: github-app-credentials}
stringData: {githubAppID: "1", githubAppInstallationID: "2", githubAppPrivateKey: not-a-key}
Y
  cat >"$INFRA_ENVS_ROOT/fake/secrets.plain/github-oauth-credentials.yaml" <<'Y'
kind: Secret
metadata: {name: github-oauth-credentials}
stringData: {githubOrg: fake-org}
Y
  cat >"$STUB_STATE/dex-config.yaml" <<'Y'
issuer: https://dex.fake.example.com
staticClients:
  - id: argocd
    name: Argo CD
    secret: secret-in-dex
    redirectURIs: [https://argocd.fake.example.com/auth/callback]
  - id: bare
    name: Bare
    redirectURIs: [https://bare.fake.example.com/callback]
Y
  # shellcheck disable=SC2028  # the \n belongs to the JSON
  echo '{"apiVersion": "v1", "kind": "ConfigMap", "metadata": {"name": "dex-config", "namespace": "sso", "labels": {"app": "dex"},
    "annotations": {"note": "keep"}}, "data": {"other.yaml": "keep\n"}}' >"$STUB_STATE/config-map.json"
  echo '{"kind": "Deployment", "metadata": {"name": "dex"}, "spec": {"template": {"metadata": {"labels": {"app": "dex"}}}}}' >"$STUB_STATE/dex.json"
  cp "$STUB_STATE/dex-config.yaml" "$STUB_STATE/loaded.yaml"
}
annotated() { # Dex's Deployment says that it runs the configuration that is there now
  H=$(openssl dgst -sha256 -r <"$STUB_STATE/dex-config.yaml" | cut -d' ' -f1) yq -i -o=json \
    '.metadata.annotations."infra-skills/dex-config-sha256" = strenv(H)' "$STUB_STATE/dex.json"
  cp "$STUB_STATE/dex-config.yaml" "$STUB_STATE/loaded.yaml"
}
loaded() { cmp -s "$STUB_STATE/dex-config.yaml" "$STUB_STATE/loaded.yaml"; } # Dex runs what the ConfigMap holds
said() { grep -qF -- "$1" "$WORK/reg.err"; }
register() { # register <client> <uris>: the returned secret in $WORK/reg.out, messages in $WORK/reg.err
  bash -euo pipefail -c 'source "$1/tools/provision-common.sh"; provision::dex_register_client "$2" "$2" "$3"' \
    _ "$REPO" "$1" "$2" >"$WORK/reg.out" 2>"$WORK/reg.err" </dev/null
}
refused() { ! register "$@"; }
env_refused() { # env_refused <variable=value...>: client app is refused with these settings of the stand-ins
  # shellcheck disable=SC2163  # the arguments are the assignments
  (export "$@"; ! register app "$NEW")
}
argocd() { # argocd <tag>: output in $WORK/<tag>.out, exit code in $WORK/<tag>.rc
  local rc=0; bash "$REPO/tools/k3s/argocd.sh" fake >"$WORK/$1.out" 2>&1 </dev/null || rc=$?; echo "$rc" >"$WORK/$1.rc"
}
out() { cat "$WORK/reg.out"; }
k8s() { cat "$STUB_STATE/secrets/dex-client-$1"; }
writes() { # writes <kind>/<name>: how often it was applied
  O=$1 yq -N 'select(.kind + "/" + .metadata.name == strenv(O)) | .kind' "$STUB_LOG.applied" | grep -c . || true
}
restarts() { grep -cE "rollout restart deploy(ment)?/dex|patch deployment dex .*\"template\"" "$STUB_LOG" || true; }
keep() { cp "$STUB_STATE/dex-config.yaml" "$STUB_STATE/before.yaml"; }
untouched() { # since keep: Dex's configuration is the same, nothing was applied, Dex not restarted
  cmp -s "$STUB_STATE/before.yaml" "$STUB_STATE/dex-config.yaml" && [[ ! -s "$STUB_LOG.applied" && "$(restarts)" == 0 ]]
}
in_step() { # in_step <client>: the printed secret is the one in Dex's config and in the Kubernetes Secret
  [[ -n "$(out)" && "$(dex "$1" .secret)" == "$(out)" && "$(k8s "$1")" == "$(out)" ]]
}
dex() { C=$1 yq ".staticClients[] | select(.id == strenv(C)) | $2" "$STUB_STATE/dex-config.yaml"; }

echo "== 1. provision::dex_register_client"
fresh lost; check "client with a secret, Kubernetes Secret missing: runs" register argocd https://argocd.fake.example.com/auth/callback
check "returns the secret Dex has" test "$(out)" = secret-in-dex
check "the Kubernetes Secret gets the secret Dex has" test "$(k8s argocd)" = secret-in-dex
check "no warning about a missing secret" bash -c '! grep -q "has no secret in config" "$1"' _ "$WORK/reg.err"
fresh stale; printf other >"$STUB_STATE/secrets/dex-client-argocd"; register argocd https://argocd.fake.example.com/auth/callback
check "a Kubernetes Secret with another value: Dex's secret is returned" test "$(out)" = secret-in-dex
check "a Kubernetes Secret with another value: corrected" test "$(k8s argocd)" = secret-in-dex
register argocd https://argocd.fake.example.com/new
check "a new redirect URI is added, the secret stays" \
  test "$(dex argocd '.secret + " " + (.redirectURIs | length | tostring)')" = "secret-in-dex 2"
fresh bare; printf from-k8s >"$STUB_STATE/secrets/dex-client-bare"; register bare https://bare.fake.example.com/callback
check "client without a secret: the warning, and the Kubernetes value" \
  bash -c 'grep -q "has no secret in config" "$1" && [[ "$(cat "$2")" == from-k8s ]]' _ "$WORK/reg.err" "$WORK/reg.out"
fresh added; register app https://app.fake.example.com/callback
check "new client: in Dex's config with the returned secret" test "$(dex app .secret)" = "$(out)"
check "new client: Kubernetes Secret with the same value" test "$(k8s app)" = "$(out)"

URI=https://argocd.fake.example.com/auth/callback NEW=https://argocd.fake.example.com/new BARE=https://bare.fake.example.com
fresh again; annotated; printf secret-in-dex >"$STUB_STATE/secrets/dex-client-argocd"; keep
check "nothing to change: runs" register argocd "$URI"
check "nothing to change: nothing written, Dex not restarted" untouched

echo "-- reads that fail, configurations that are not Dex's"
for id in argocd app; do
  fresh "noread-$id"; keep
  STUB_READ_FAIL=config check "$id, the configuration cannot be read: an error" refused "$id" "$NEW"
  check "$id, the configuration cannot be read: nothing written" untouched
done
fresh nosecretread; keep
STUB_READ_FAIL=secret check "the Kubernetes Secret cannot be read: an error" refused bare "$BARE/callback"
check "the Kubernetes Secret cannot be read: nothing written" untouched
n=0
for bad in null '' '{}' '{staticClients: []}' '{issuer: ""}' '[a, b]' text '{issuer: [' '{issuer: https://x, staticClients: {a: b}}' \
  '{issuer: https://x, staticClients: [{id: app, secret: a}, {id: app, secret: b}]}'; do
  n=$((n+1)); fresh "bad$n"; printf '%s\n' "$bad" >"$STUB_STATE/dex-config.yaml"; keep
  check "configuration '$bad': an error" refused app https://app.fake.example.com/callback
  check "configuration '$bad': nothing written" untouched
done
for kind in 'public: true' 'secretEnv: BARE_SECRET'; do
  fresh "kind-${kind%%:*}"; K="{$kind}" yq -i '.staticClients[1] += env(K)' "$STUB_STATE/dex-config.yaml"; keep
  check "a client that has no secret on purpose ($kind): an error" refused bare "$BARE/callback"
  check "a client that has no secret on purpose ($kind): nothing written" untouched
  fresh "inline-${kind%%:*}"; K="{$kind, secret: of-bare}" yq -i '.staticClients[1] += env(K)' "$STUB_STATE/dex-config.yaml"; annotated; keep
  check "such a client with a secret all the same ($kind), a new redirect URI: an error" refused bare "$BARE/other"
  check "such a client with a secret all the same ($kind), a new redirect URI: nothing written, says why" \
    bash -c '[[ "$1" == yes ]] && grep -q "does not change such a client" "$2"' _ "$(untouched && echo yes)" "$WORK/reg.err"
  printf of-bare >"$STUB_STATE/secrets/dex-client-bare"
  check "such a client with a secret all the same ($kind), nothing to change: runs" register bare "$BARE/callback"
  check "such a client with a secret all the same ($kind), nothing to change: nothing written" untouched
done

echo "-- a client without a secret in Dex: both places get the same one"
for c in "k8s callback" "k8s other" "none callback" "none other"; do
  have=${c% *} uri=${c#* }; fresh "both-$have-$uri"
  [[ "$have" == none ]] || printf from-k8s >"$STUB_STATE/secrets/dex-client-bare"
  register bare "$BARE/$uri" || true
  check "Secret: $have, URI: $uri: Dex and the Kubernetes Secret have the returned one" in_step bare
  [[ "$have" == none ]] || check "Secret: $have, URI: $uri: it is the Secret's value" test "$(out)" = from-k8s
  check "Secret: $have, URI: $uri: Dex restarted once, the other client unchanged" \
    test "$(restarts) $(dex argocd .secret)" = "1 secret-in-dex"
done
check "the requested URI was added, the old one kept" \
  test "$(dex bare '.redirectURIs | sort | join(" ")')" = "$BARE/callback $BARE/other"
fresh digits; printf 0123456789 >"$STUB_STATE/secrets/dex-client-bare"; register bare "$BARE/callback" || true
check "a secret of digits stays a string in Dex's config" test "$(dex bare '.secret | tag')" = '!!str'

echo "-- one write, with the authoritative value"
fresh once; register argocd "$NEW" || true
check "Kubernetes Secret missing: Secret and ConfigMap written once" \
  test "$(writes Secret/dex-client-argocd) $(writes ConfigMap/dex-config)" = "1 1"
fresh once-new; register app "$NEW" || true
check "new client: Secret and ConfigMap written once" \
  test "$(writes Secret/dex-client-app) $(writes ConfigMap/dex-config)" = "1 1"

echo "-- writes that fail"
quiet() { # the messages hold no secret of an object that was sent, as it is or in base64
  local s; for s in secret-in-dex $(yq -N 'select(.kind == "Secret") | .data.secret' "$STUB_LOG.applied") "$(dex app .secret)"; do
    [[ -z "$s" ]] || ! LC_ALL=C grep -qF -e "$s" -e "$(printf %s "$s" | base64 | tr -d '\n')" -e "$(printf %s "$s" | base64 -d 2>/dev/null || echo "$s")" "$WORK/reg.err" || return 1
  done
}
for kind in Secret ConfigMap; do
  for id in argocd bare app; do
    fresh "reject-$kind-$id"
    STUB_APPLY_FAIL=$kind check "$kind rejected, client $id: an error" refused "$id" "$NEW"
    check "$kind rejected, client $id: no secret returned, Dex not restarted" test "$(out)/$(restarts)" = /0
    check "$kind rejected, client $id: no secret in the message" quiet
    check "$kind rejected, client $id: says which object, where, the exit status and why" \
      grep -qE "Could not write $kind 'dex-(client-$id|config)' in namespace 'sso': kubectl exit status 1, not permitted" "$WORK/reg.err"
    register "$id" "$NEW" || true
    check "$kind rejected, client $id: a re-run repairs it" in_step "$id"
  done
done
while IFS='|' read -r text why; do
  fresh why; STUB_FAIL_TEXT=$text STUB_APPLY_FAIL=Secret register app "$NEW" || true
  check "'$text': $why, no secret in the message" bash -c '[[ "$1" == yes ]] && grep -q "exit status 1, $2 (" "$3"' _ "$(quiet && echo yes)" "$why" "$WORK/reg.err"
done <<'T'
The Secret "dex-client-app" is invalid: data:|refused as invalid
Error from server (Conflict):|conflict
Unable to connect to the server: dial tcp: i/o timeout|cluster not reachable
error: something new|reason not known
T
fresh orgs; yq -i '.connectors = [{"type": "github", "config": {"orgs": [{"name": "a"}]}}]' "$STUB_STATE/dex-config.yaml"
orgs() { bash -euo pipefail -c 'source "$1/tools/provision-common.sh"; provision::dex_set_github_orgs sso a b' _ "$REPO" >"$WORK/reg.out" 2>"$WORK/reg.err"; }
norgs() { ! orgs; }
STUB_APPLY_FAIL=ConfigMap check "dex_set_github_orgs, ConfigMap rejected: an error" norgs
check "dex_set_github_orgs, ConfigMap rejected: no secret in the message, says which object" bash -c \
  '! grep -q secret-in-dex "$1" && grep -q "Could not write ConfigMap .*exit status 1" "$1"' _ "$WORK/reg.err"
check "dex_set_github_orgs: runs" orgs
check "dex_set_github_orgs: the org is there" test "$(yq '.connectors[0].config.orgs[].name' "$STUB_STATE/dex-config.yaml" | xargs)" = "a b"
fresh lost-secret; STUB_APPLY_LOST=Secret check "the Secret is not there after its apply: an error" refused argocd "$URI"
fresh lost-config; STUB_APPLY_LOST=ConfigMap check "Dex's config is unchanged after its apply: an error" refused bare "$BARE/callback"
fresh lost-uri; printf secret-in-dex >"$STUB_STATE/secrets/dex-client-argocd"
STUB_APPLY_LOST=uris check "the new redirect URI is not there after the write: an error" refused argocd "$NEW"
check "the new redirect URI is not there after the write: no secret returned, Dex not restarted" test "$(out)/$(restarts)" = /0
fresh drops-uri; STUB_SECRET_DROPS=1 check "a redirect URI is gone after only the Secret was written: an error" refused argocd "$URI"
check "a redirect URI is gone after only the Secret was written: no ConfigMap written, says which, no secret returned" bash -c \
  '[[ "$1" == 0/ ]] && grep -F "lacks redirect URIs" "$2" | grep -qF "$3"' _ "$(writes ConfigMap/dex-config)/$(out)" "$WORK/reg.err" "$URI"
fresh norestart; STUB_RESTART_FAIL=1 check "Dex cannot be restarted: an error" refused app "$NEW"
check "Dex cannot be restarted: says how to do it" grep -q "rollout restart deployment/dex" "$WORK/reg.err"

echo "-- something else changes Dex's configuration between the read and the write"
for id in argocd bare app; do
  fresh "change-$id"; STUB_CHANGE=once check "$id, changed once: runs" register "$id" "$NEW"
  check "$id, changed once: the other change is still there" test "$(dex other7 .secret)" = of-other7
  check "$id, changed once: the new redirect URI is there too, the secret is the same everywhere" \
    bash -c '[[ "$1" == *"$2"* && "$3" == yes ]]' _ "$(dex "$id" '.redirectURIs | join(" ")')" "$NEW" "$(in_step "$id" && echo yes)"
  check "$id, changed once: Dex runs the result" loaded
done
check "a new secret is the same in every attempt: the Secret is written once" test "$(writes Secret/dex-client-app)" = 1
fresh change-drop; STUB_CHANGE=once STUB_CHANGE_DROP=app check "changed once, and the new Secret is gone: runs" register app "$NEW"
check "changed once, and the new Secret is gone: written again with the same value, the same everywhere" bash -c '[[ "$1 $2 $3" == "2 1 yes" ]]' _ \
  "$(writes Secret/dex-client-app)" "$(yq -N 'select(.kind == "Secret") | .data.secret' "$STUB_LOG.applied" | sort -u | grep -c .)" "$(in_step app && echo yes)"
fresh change-always; STUB_CHANGE=always check "changed before every write: an error" refused app "$NEW"
check "changed before every write: stops after five attempts, and says why" \
  bash -c '[[ "$1" == 5 ]] && grep -q "kept changing" "$2"' _ "$(writes ConfigMap/dex-config)" "$WORK/reg.err"
check "changed before every write: every other change is still there" test "$(yq '.staticClients | length' "$STUB_STATE/dex-config.yaml")" = 7
check "changed before every write: no secret returned, Dex not restarted" test "$(out)/$(restarts)" = /0
for id in argocd app; do
  fresh "change-secret-$id"; STUB_CHANGE=once STUB_CHANGE_SECRET=$id check "$id, changed once, and its Secret replaced: an error" refused "$id" "$NEW"
  check "$id, changed once, and its Secret replaced: the new value is kept, and the error says so" \
    bash -c '[[ "$1" == replaced ]] && grep -q "Something else replaced Secret" "$2"' _ "$(k8s "$id")" "$WORK/reg.err"
  check "$id, changed once, and its Secret replaced: no secret returned, Dex not restarted" test "$(out)/$(restarts)" = /0
done
fresh change-both; STUB_CHANGE=once STUB_CHANGE_SECRET=app STUB_CHANGE_CLIENT=app check "something else registered the same client: runs" register app "$NEW"
check "something else registered the same client: its secret is taken, the same everywhere" \
  bash -c '[[ "$1 $2" == "replaced yes" ]]' _ "$(out)" "$(in_step app && echo yes)"
fresh others; before=$(jq -S . "$STUB_STATE/config-map.json"); register app "$NEW" || true
check "labels, annotations and other keys of the ConfigMap are kept" test "$(jq -S . "$STUB_STATE/config-map.json")" = "$before"
check "the write names the resourceVersion that was read" \
  test "$(yq -N 'select(.kind == "ConfigMap") | .metadata.resourceVersion' "$STUB_LOG.applied")" = 7
fresh noversion; : >"$STUB_STATE/version"; keep
check "a ConfigMap without a resourceVersion: an error" refused app "$NEW"
check "a ConfigMap without a resourceVersion: nothing written" untouched
fresh absent; rm "$STUB_STATE/dex-config.yaml"
check "no ConfigMap: an error" refused app "$NEW"
check "no ConfigMap: says that Dex is not provisioned" said "not been provisioned"
fresh blind; STUB_READ_FAIL=config register app "$NEW" || true
check "a ConfigMap that cannot be read is not called absent" bash -c \
  'grep -q "Could not read ConfigMap" "$1" && ! grep -q "not been provisioned" "$1"' _ "$WORK/reg.err"

echo "-- values shared through YAML anchors"
anchors() { # argocd and bare share the redirect list, argocd takes its secret through an alias
  printf 'issuer: https://x\ns: &s secret-in-dex\nstaticClients:\n  - id: argocd\n    secret: *s\n    redirectURIs: &u [%s]\n  - id: bare\n    secret: of-bare\n    redirectURIs: *u\n' "$URI" >"$STUB_STATE/dex-config.yaml"
}
for id in argocd bare; do
  fresh "anchor-$id"; anchors; keep
  check "shared list, a new URI for $id: an error" refused "$id" "$NEW"
  check "shared list, a new URI for $id: nothing written, says why" bash -c '[[ "$1" == yes ]] && grep -q "YAML anchors" "$2"' _ "$(untouched && echo yes)" "$WORK/reg.err"
done
fresh anchor-app; anchors
check "shared list, another client: runs" register app "$NEW"
check "shared list, another client: added, the two still share" bash -c '[[ "$1" == yes ]] && grep -q "redirectURIs: \*" "$2"' _ "$(in_step app && echo yes)" "$STUB_STATE/dex-config.yaml"
fresh anchor-same; anchors; check "shared list, nothing to add: runs" register argocd "$URI"
check "shared list, nothing to add: the secret behind the alias is returned" test "$(out)" = secret-in-dex

echo "-- YAML that loses values when it is read"
secret_b64() { bash -euo pipefail -c 'source "$1/tools/provision-common.sh"; provision::dex_client_secret_b64 "$2"' _ "$REPO" "$1" >"$WORK/reg.out" 2>"$WORK/reg.err"; }
nosecret() { ! secret_b64 "$1"; }
n=0
while IFS='|' read -r why client more; do # the configuration: a client argocd with these lines, and what else is there
  for id in argocd app; do
    n=$((n+1)); fresh "lossy$n"; printf stored-in-k8s >"$STUB_STATE/secrets/dex-client-argocd"
    printf "issuer: https://x\n${more}staticClients:\n  - id: argocd\n    redirectURIs: [%s]\n    ${client}\n" "$URI" >"$STUB_STATE/dex-config.yaml"; keep
    check "'$client$more', client $id: an error" refused "$id" "$NEW"
    check "'$client$more', client $id: nothing written, the Kubernetes Secret as it was, says '$why'" bash -c \
      '[[ "$1" == yes/stored-in-k8s ]] && grep -qF -- "$2" "$3" && grep -q "Write the values out" "$3"' _ "$(untouched && echo yes)/$(k8s argocd)" "$why" "$WORK/reg.err"
    check "'$client$more', client $id: no secret in the message" bash -c '! grep -qE "of-argocd|0123" "$1"' _ "$WORK/reg.err"
  done
  check "'$client$more': dex_client_secret_b64 refuses it too, and says why" bash -c '[[ "$1" == yes ]] && grep -qF -- "$2" "$3"' _ \
    "$(nosecret argocd && [[ -z "$(out)" ]] && echo yes)" "$why" "$WORK/reg.err"
done <<'T'
merge key (<<)|<<: {secret: of-argocd}|
merge key (<<)|<<: *s|shared: &s {secret: of-argocd}\n
merge key (<<)|!!merge <<: {secret: of-argocd}|
merge key (<<)|<<: [*s]|shared: &s {secret: of-argocd}\n
merge key (<<)|secret: of-argocd|connectors: [{config: {<<: {a: b}}}]\n
same key twice|secret: of-argocd\n    secret:|
same key twice|secret: of-argocd|staticClients: [{id: app, secret: first}]\n
not text|secret: false|
not text|secret: 0123|
not text|secret: *s|shared: &s 0123\n
not text|secret: !!binary b2YtYXJnb2Nk|
not text|secret: yes|
public is not true or false|secret: of-argocd\n    public: yes|
public is not true or false|public: on|
public is not true or false|public: No|
public is not true or false|public: "true"|
public is not true or false|public: 1|
public is not true or false|public: !!bool yes|
public is not true or false|public: *p|p: &p yes\n
key that is not plain text|!!binary c2VjcmV0: of-argocd|
key that is not plain text|!foo secret: of-argocd|
key that is not plain text|secret: of-argocd\n    1: x|
alias as a key|*k : of-argocd|k: &k secret\n
alias as a key|secret: of-argocd|k: &k type\nconnectors: [{*k : github}]\n
T
for v in '"<<"' "'<<: {secret: x}'" '"0123"' 'a<<b'; do
  n=$((n+1)); fresh "lossy$n"; printf 'issuer: https://x\n# <<: *s\nstaticClients:\n  - id: argocd\n    name: "<<"\n    secret: %s\n' "$v" >"$STUB_STATE/dex-config.yaml"
  want=$(dex argocd .secret)
  check "the text $v is no merge key and no number: runs, the secret stays" bash -c '[[ "$1" == "yes $2" ]]' _ "$(register argocd "$NEW" && in_step argocd && echo yes) $(out)" "$want"
done

for c in 'public: true|bare' 'public: True|bare' 'public: FALSE|bare' 'public:|bare' 'public: ~|bare' '"name": "yes" # yes|bare' 'name: yes|bare'; do
  n=$((n+1)); fresh "lossy$n"; printf "issuer: https://x # public: yes\nenablePasswordDB: yes\nstaticPasswords:\n  - email: a@fake.example.com\n    hash: '\$2a\$10\$x'\nstaticClients:\n  - id: bare\n    ${c%%|*}\n  - {\"id\": \"argocd\", !!str secret: 'yes'}\n  - id: 'on'\n    \"secret\": \"off\"\n" >"$STUB_STATE/dex-config.yaml"
  check "an ordinary configuration with '${c%%|*}': runs, the secrets stay" bash -c '[[ "$1" == "yes yes off" ]]' _ \
    "$(register argocd "$NEW" && in_step argocd && echo yes) $(out) $(dex on .secret)"
done

echo "-- secrets that a shell variable cannot hold"
block() { S=$1 C=$2 yq -i '(.staticClients[] | select(.id == strenv(C))).secret = strenv(S) | .. style=""' "$STUB_STATE/dex-config.yaml"; }
fresh dexnl; block $'with-newline\n' argocd; annotated; keep
check "Dex's secret ends in a newline: an error" refused argocd "$NEW"
check "Dex's secret ends in a newline: nothing written, Dex not restarted" untouched
check "Dex's secret ends in a newline: says what to do" said "edit configmap dex-config"
fresh dexnl2; printf 'issuer: https://x\nstaticClients:\n  - id: argocd\n    redirectURIs: [%s]\n    secret: |+\n      last\n\n\n' "$URI" >"$STUB_STATE/dex-config.yaml"; keep
check "the newlines are the last bytes of the configuration: an error" refused argocd "$NEW"
check "the newlines are the last bytes of the configuration: nothing written" untouched
check "another client: runs" register app "$NEW"
check "another client: those newlines are kept" test "$(dex argocd '.secret | length')" = 7
for c in 'newline|with-newline\n' 'NUL|with\0nul' 'bytes|\xff\xfe'; do
  for id in bare argocd app; do
    fresh "k8s-${c%%|*}-$id"
    # shellcheck disable=SC2059  # the format is the test case, with its escapes
    printf "${c#*|}" >"$STUB_STATE/secrets/dex-client-$id"; cp "$STUB_STATE/secrets/dex-client-$id" "$WORK/bytes"; keep
    check "Kubernetes Secret with ${c%%|*}, client $id: an error" refused "$id" "$NEW"
    check "Kubernetes Secret with ${c%%|*}, client $id: nothing written, the Secret as it was" \
      bash -c '"$1" && cmp "$2" "$3"' _ "$(untouched && echo true || echo false)" "$WORK/bytes" "$STUB_STATE/secrets/dex-client-$id"
    check "Kubernetes Secret with ${c%%|*}, client $id: says what to do" said "delete secret dex-client-$id"
  done
done

echo "-- a tool that fails is not an answer"
broken() { # broken <tool> <text in its arguments>: from now on this tool fails when called with it
  mkdir -p "$WORK/shims"; rm -f "$WORK/shims"/*
  printf '#!/bin/bash\n[[ "$*" != *%q* ]] || { echo "%s: killed" >&2; exit 5; }\nexec %q "$@"\n' "$2" "$1" "$(command -v "$1")" >"$WORK/shims/$1"
  chmod +x "$WORK/shims/$1"
}
fresh broken-public; yq -i '.staticClients[1].public = true' "$STUB_STATE/dex-config.yaml"; keep
broken jq 'public == true'; PATH="$WORK/shims:$PATH" check "public or not cannot be told: an error" refused bare "$BARE/callback"
check "public or not cannot be told: nothing written" untouched
while IFS='|' read -r tool text; do
  fresh broken; printf from-k8s >"$STUB_STATE/secrets/dex-client-bare"; keep; broken "$tool" "$text"
  PATH="$WORK/shims:$PATH" check "$tool fails at '$text': an error" refused bare "$BARE/other"
  check "$tool fails at '$text': nothing written, no secret returned" bash -c '[[ "$1" == yes && ! -s "$2" ]]' _ "$(untouched && echo yes)" "$WORK/reg.out"
done <<'T'
jq|.metadata.resourceVersion |
jq|staticClients // [])[]
jq|length
jq|tostring | @base64
jq|split(",")
jq|-Rrs @base64
jq|-Rsc .
jq|annotations[$a]
base64|-d
yq|with(.staticClients
yq|explode(.)
T
fresh broken-secret; keep; broken jq '{apiVersion: "v1"'
PATH="$WORK/shims:$PATH" check "the new Secret cannot be built: an error" refused argocd "$URI"
check "the new Secret cannot be built: nothing written" untouched
fresh broken-map; keep; broken jq '.metadata.resourceVersion = $v'
PATH="$WORK/shims:$PATH" check "the new ConfigMap cannot be built: an error" refused app "$NEW"
check "the new ConfigMap cannot be built: not written, Dex not restarted" \
  bash -c '[[ "$1" == 0/0 ]] && cmp "$2/before.yaml" "$2/dex-config.yaml"' _ "$(writes ConfigMap/dex-config)/$(restarts)" "$STUB_STATE"
for what in config secret deploy; do
  fresh "read-$what"; keep; STUB_READ_FAIL=$what check "reading fails ($what): an error" refused bare "$BARE/other"
  check "reading fails ($what): nothing written, Dex not restarted" untouched
done

echo "-- Dex runs the configuration that is there"
fresh rerun; STUB_RESTART_FAIL=1 register app "$NEW" || true
check "after a restart that failed: Dex still runs the old configuration" bash -c '! "$@"' _ cmp -s "$STUB_STATE/dex-config.yaml" "$STUB_STATE/loaded.yaml"
STUB_RESTART_FAIL=1 check "a re-run that cannot restart Dex either: an error" refused app "$NEW"
check "a re-run restarts Dex" bash -c '[[ "$1" == yes ]]' _ "$(register app "$NEW" && loaded && echo yes)"
: >"$STUB_LOG"; : >"$STUB_LOG.applied"; keep
check "the run after that: runs" register app "$NEW"
check "the run after that: nothing written, Dex not restarted" untouched
fresh unknown; printf secret-in-dex >"$STUB_STATE/secrets/dex-client-argocd"; keep
register argocd "$URI" || true
check "a Deployment that does not say what it runs: restarted once, nothing else written" \
  test "$(restarts) $(cat "$STUB_LOG.applied")" = "1 "
register argocd "$URI" || true
check "a Deployment that does not say what it runs: the next run leaves it alone" test "$(restarts)" = 1
printf '# by hand\n' >>"$STUB_STATE/dex-config.yaml"; register argocd "$URI" || true
check "a configuration changed by something else: Dex is restarted to load it" bash -c '[[ "$1 $2" == "2 yes" ]]' _ "$(restarts)" "$(loaded && echo yes)"
check "the patch keeps the rest of the pod template" test "$(jq -r .spec.template.metadata.labels.app "$STUB_STATE/dex.json")" = dex
for what in ConfigMap restart note; do # kubectl fails, and the change was made all the same
  fresh "after-$what"; rc=0; STUB_FAIL_AFTER=$what register app "$NEW" || rc=$?
  check "$what changed, and then kubectl fails: an error, only a warning for the note" test "$rc" = "$([[ "$what" == note ]] && echo 0 || echo 1)"
  check "$what changed, and then kubectl fails: the message leaves open what happened" bash -c \
    'grep -qE "may (have been made|still run its previous|restart Dex once more)" "$1" && ! grep -qE "is not registered as asked|it still runs|the next run restarts|re-run tries again" "$1"' _ "$WORK/reg.err"
  check "$what changed, and then kubectl fails: after a re-run Dex runs the client" bash -c '[[ "$1" == yes ]]' _ "$(register app "$NEW" && loaded && in_step app && echo yes)"
done

note() { jq -r '.metadata.annotations["infra-skills/dex-config-sha256"] // "none"' "$STUB_STATE/dex.json"; }
github() { # github <name>: as fresh, with the org a; Dex runs that, and its Deployment says so
  fresh "$1"; yq -i '.connectors = [{"type": "github", "config": {"orgs": [{"name": "a"}]}}]' "$STUB_STATE/dex-config.yaml"
  annotated; printf secret-in-dex >"$STUB_STATE/secrets/dex-client-argocd"; keep
}
github orgs-note; check "dex_set_github_orgs, a new org: runs" orgs
check "dex_set_github_orgs, a new org: Dex runs it, the note of the old configuration is gone" bash -c '[[ "$1" == "yes none" ]]' _ "$(loaded && echo yes) $(note)"
cp "$STUB_STATE/before.yaml" "$STUB_STATE/dex-config.yaml" # and then someone undoes the change
check "dex_set_github_orgs, then the change is undone: a registration restarts Dex" bash -c '[[ "$1" == yes ]]' _ "$(register argocd "$URI" && loaded && echo yes)"
github orgs-same; yq -i '.connectors[0].config.orgs += {"name": "b"}' "$STUB_STATE/dex-config.yaml"; annotated; keep; before=$(note)
check "dex_set_github_orgs, nothing to change: runs" orgs
check "dex_set_github_orgs, nothing to change: nothing written, the note stays" bash -c '[[ "$1" == "yes $2" ]]' _ "$(untouched && echo yes) $(note)" "$before"
for c in STUB_NOTE_FAIL=1 STUB_READ_FAIL=deploy; do
  github "orgs-$c"; before=$(note)
  check "dex_set_github_orgs, the note cannot be taken back ($c): an error" bash -c '[[ "$1" == yes ]]' _ "$(export "${c?}"; norgs && echo yes)"
  check "dex_set_github_orgs, the note cannot be taken back ($c): nothing changed, says so" bash -c \
    '[[ "$1" == "yes $2" ]] && grep -q "orgs were not changed" "$3"' _ "$(untouched && echo yes) $(note)" "$before" "$WORK/reg.err"
done
for c in FAIL_AFTER=ConfigMap LATE_KILL=1; do # ended after the write, before the restart or before the end of the wait
  github "orgs-cut-$c"; check "dex_set_github_orgs, ended early ($c): an error" bash -c '[[ "$1" == yes ]]' _ "$(export "STUB_$c"; norgs && echo yes)"
  : >"$STUB_LOG"; : >"$STUB_LOG.applied"; keep
  check "dex_set_github_orgs, ended early ($c): a re-run restarts Dex, writes nothing else, and notes what it runs" bash -c '[[ "$1" == "yes 1 yes" ]]' _ \
    "$(orgs && loaded && echo yes) $(restarts) $([[ "$(note)" == "$(openssl dgst -sha256 -r <"$STUB_STATE/dex-config.yaml" | cut -d' ' -f1)" && ! -s "$STUB_LOG.applied" ]] && echo yes)"
  check "dex_set_github_orgs, ended early ($c): the run after that restarts nothing, no warning" bash -c '[[ "$1" == "yes 1" ]] && ! grep -q "Not noted" "$2"' _ "$(orgs && echo yes) $(restarts)" "$WORK/reg.err"
done
same() { github "$1"; yq -i '.connectors[0].config.orgs += {"name": "b"}' "$STUB_STATE/dex-config.yaml"; } # the orgs are right, Dex runs the old ones
for c in READ_FAIL=deploy RESTART_FAIL=1; do
  same "orgs-behind-$c"; check "dex_set_github_orgs, nothing to change, $c: an error" bash -c '[[ "$1" == yes ]]' _ "$(export "STUB_$c"; norgs && echo yes)"
done
for c in NO_REPLICAS=dex NOTE_FAIL=1; do
  same "orgs-behind-$c"; check "dex_set_github_orgs, nothing to change, $c: one restart, no note, a warning" bash -c \
    '[[ "$1" == "yes 1 none" ]] && grep -q "Not noted on Deployment" "$2"' _ "$(export "STUB_$c"; orgs && echo yes) $(restarts) $(note)" "$WORK/reg.err"
done
same orgs-behind-LATE_CHANGE=once
check "dex_set_github_orgs, nothing to change, something else changes the configuration during the restart: Dex runs that one, with a note" bash -c \
  '[[ "$1" == "yes 2 yes" ]] && ! grep -q "Not noted" "$2"' _ "$(STUB_LATE_CHANGE=once orgs && loaded && echo yes) $(restarts) $([[ "$(note)" != none ]] && echo yes)" "$WORK/reg.err"
live_orgs() { yq '[.connectors[0].config.orgs[].name] | join(" ")' "$STUB_STATE/$1.yaml"; }
github orgs-cut-back; check "dex_set_github_orgs, ended early: an error" bash -c '[[ "$1" == yes ]]' _ "$(export STUB_FAIL_AFTER=ConfigMap; norgs && echo yes)"
check "dex_set_github_orgs, ended early, then the old orgs are put back during the restart of the re-run: written again, and Dex runs them" test \
  "$(STUB_LATE_RESTORE=once orgs && echo yes) $(live_orgs dex-config), $(live_orgs loaded)" = "yes a b, a b"
: >"$STUB_LOG"; rc=0; orgs || rc=$?; : >"$STUB_LOG"; orgs || rc=$?
check "dex_set_github_orgs, a healthy re-run: one read of the configuration, no restart" test \
  "$rc $(grep -c "^kubectl .*get .*dex-config" "$STUB_LOG") $(restarts)" = "0 1 0"
same orgs-behind-nodex; STUB_NO_DEX=1 check "dex_set_github_orgs, nothing to change, no Deployment of Dex: runs" orgs
check "dex_set_github_orgs, nothing to change, no Deployment of Dex: no warning about its note" bash -c '! grep -q "Not noted" "$1"' _ "$WORK/reg.err"
github orgs-nodex; STUB_NO_DEX=1 check "dex_set_github_orgs, no Deployment of Dex: runs" orgs
check "dex_set_github_orgs, no Deployment of Dex: the org is there" test "$(yq '.connectors[0].config.orgs[].name' "$STUB_STATE/dex-config.yaml" | xargs)" = "a b"
for c in "another org" "the same orgs"; do # the configuration holds every client secret: none of it is for a log
  github "orgs-trace-${c// /-}"; [[ "$c" != "the same"* ]] || yq -i '.connectors[0].config.orgs += {"name": "b"}' "$STUB_STATE/dex-config.yaml"
  mkdir -p "$WORK/orgs-tmp"
  check "dex_set_github_orgs under set -x, $c: runs" bash -c 'TMPDIR=$2 bash -xeuo pipefail -c '"'"'source "$1/tools/provision-common.sh"; provision::dex_set_github_orgs sso a b; : after'"'"' _ "$1" >"$3" 2>&1' \
    _ "$REPO" "$WORK/orgs-tmp" "$WORK/reg.err"
  check "dex_set_github_orgs under set -x, $c: traced, no secret in the trace, the messages or an argument" bash -c \
    'grep -q "^+ : after" "$1" && ! grep -qe secret-in-dex -e "$(printf secret-in-dex | base64)" "$1" "$2"' _ "$WORK/reg.err" "$STUB_LOG"
  check "dex_set_github_orgs under set -x, $c: no file left" test -z "$(ls -A "$WORK/orgs-tmp")"
done
github orgs-rejected-tmp; mkdir -p "$WORK/orgs-tmp2"
check "dex_set_github_orgs, ConfigMap rejected: an error, no file left" bash -c '[[ "$1" == yes && -z "$(ls -A "$2")" ]]' _ "$(export STUB_APPLY_FAIL=ConfigMap TMPDIR="$WORK/orgs-tmp2"; norgs && echo yes)" "$WORK/orgs-tmp2"
github orgs-keep; check "dex_set_github_orgs, a new org: labels, annotations and other keys of the ConfigMap stay" bash -c '[[ "$1" == "yes dex keep keep" ]]' _ \
  "$(orgs && echo yes) $(jq -r '.metadata.labels.app + " " + .metadata.annotations.note + " " + (.data["other.yaml"] | rtrimstr("\n"))' "$STUB_STATE/config-map.json")"
github orgs-conflict; check "dex_set_github_orgs, something else adds a client before the write: that client and the orgs are there" bash -c '[[ "$1" == "yes of-other7 a b" ]]' _ \
  "$(export STUB_CHANGE=once; orgs && loaded && echo yes) $(dex other7 .secret) $(yq '.connectors[0].config.orgs[].name' "$STUB_STATE/dex-config.yaml" | xargs)"
github orgs-conflicts; check "dex_set_github_orgs, that before each write: an error, the orgs as they were" bash -c '[[ "$1" == "yes a" ]] && grep -q "keeps changing" "$2"' _ \
  "$(export STUB_CHANGE=always; norgs && echo yes) $(yq '.connectors[0].config.orgs[].name' "$STUB_STATE/dex-config.yaml" | xargs)" "$WORK/reg.err"
github orgs-restart; check "dex_set_github_orgs, a new org, Dex cannot be restarted: an error that says so" bash -c '[[ "$1" == yes ]] && grep -q "Could not confirm the restart of Dex" "$2"' _ \
  "$(export STUB_RESTART_FAIL=1; norgs && echo yes)" "$WORK/reg.err"
github orgs-noread; check "dex_set_github_orgs, the configuration cannot be read: an error that does not call it missing, nothing changed" bash -c \
  '[[ "$1" == yesyes ]] && grep -q "Could not read ConfigMap" "$2" && ! grep -q "not found" "$2"' _ "$(export STUB_READ_FAIL=config; norgs && echo yes)$(untouched && echo yes)" "$WORK/reg.err"
fresh nodeploy; STUB_NO_DEX=1 check "no Deployment of Dex: runs" register app "$NEW"
check "no Deployment of Dex: a warning, no restart" bash -c '[[ "$1" == 0 ]] && grep -q "No Deployment" "$2"' _ "$(restarts)" "$WORK/reg.err"
fresh slow; annotated; printf secret-in-dex >"$STUB_STATE/secrets/dex-client-argocd"
STUB_NO_REPLICAS=dex register argocd "$URI" || true
check "nothing to change, Dex not ready: a warning, no restart" bash -c '[[ "$1" == 0 ]] && grep -q "Dex is not ready" "$2"' _ "$(restarts)" "$WORK/reg.err"

for c in "app $NEW" "argocd $URI"; do
  id=${c% *}; fresh "late-$id"
  [[ "$id" == app ]] || { annotated; printf secret-in-dex >"$STUB_STATE/secrets/dex-client-$id"; }
  STUB_LATE_CHANGE=once check "$id, a change while Dex starts: runs" register "$id" "${c#* }"
  check "$id, a change while Dex starts: Dex runs it too, the other client is kept" \
    bash -c '[[ "$1 $2" == "yes 1" ]]' _ "$(loaded && in_step "$id" && echo yes)" "$(grep -c 'id: late' "$STUB_STATE/dex-config.yaml")"
done
check "a change during the wait without a restart: the next attempt restarts Dex, once" test "$(restarts)" = 1
fresh late-kept; annotated; printf secret-in-dex >"$STUB_STATE/secrets/dex-client-argocd"; keep
STUB_LATE_CHANGE=once STUB_RESTART_FAIL=1 check "a change during the wait, and then Dex cannot be restarted: an error" refused argocd "$URI"
cp "$STUB_STATE/dex-config.yaml" "$STUB_STATE/loaded.yaml"; cp "$STUB_STATE/before.yaml" "$STUB_STATE/dex-config.yaml" # Dex loaded the change, which is then undone
check "a change during the wait, and then Dex cannot be restarted: a re-run restarts Dex" bash -c '[[ "$1" == yes ]]' _ "$(register argocd "$URI" && loaded && echo yes)"

# Something else puts the old configuration back while Dex starts, and Dex loads that one.
for id in argocd app; do
  fresh "restore-$id"; STUB_LATE_RESTORE=once check "$id, the old configuration is put back during the wait: runs" register "$id" "$NEW"
  check "$id, the old configuration is put back during the wait: Dex runs the new one, one restart per attempt" \
    bash -c '[[ "$1 $2" == "yes 2" ]]' _ "$(loaded && in_step "$id" && echo yes)" "$(restarts)"
  : >"$STUB_LOG"; : >"$STUB_LOG.applied"; keep; register "$id" "$NEW" || true
  check "$id, the old configuration is put back during the wait: the run after that changes nothing" untouched
done
for c in "five attempts|STUB_LATE_RESTORE=always" "the second write fails|STUB_LATE_RESTORE=once STUB_APPLY_FAIL=late" "killed during the wait|STUB_LATE_RESTORE=once STUB_LATE_KILL=1"; do
  fresh "restore-${c%%|*}"
  # shellcheck disable=SC2086  # variable assignments
  check "the old configuration is put back, ${c%%|*}: an error" env_refused ${c#*|}
  check "the old configuration is put back, ${c%%|*}: Dex runs the old one, no secret returned" bash -c \
    'cmp "$1/previous.yaml" "$1/loaded.yaml" && [[ -z "$2" ]]' _ "$STUB_STATE" "$(out)"
  check "the old configuration is put back, ${c%%|*}: a re-run makes Dex load the new one" bash -c '[[ "$1" == yes ]]' _ \
    "$(register app "$NEW" && loaded && in_step app && echo yes)"
done
fresh undone; annotated; printf secret-in-dex >"$STUB_STATE/secrets/dex-client-argocd"; keep
check "killed while Dex starts with the new configuration: an error" env_refused STUB_LATE_KILL=1
cp "$STUB_STATE/before.yaml" "$STUB_STATE/dex-config.yaml" # and then someone undoes the change
check "killed while Dex starts, then the change is undone: a run with nothing to write restarts Dex" bash -c '[[ "$1" == yes ]]' _ \
  "$(register argocd "$URI" && loaded && echo yes)"
fresh notready; STUB_NO_REPLICAS=dex register app "$NEW" || true
check "Dex was not ready after its restart: a re-run restarts it, the one after that does not" test "$(restarts)$(register app "$NEW" && restarts)$(register app "$NEW" && restarts)" = 122
for c in "app=replaced|$NEW" "app=|$NEW" "argocd=replaced|$URI"; do
  s=${c%%|*} id=${c%%=*}; fresh "late-secret-$s"
  [[ "$id" == app ]] || { annotated; printf secret-in-dex >"$STUB_STATE/secrets/dex-client-$id"; }
  STUB_LATE_SECRET=$s check "the Kubernetes Secret changes during the wait ($s): an error" refused "$id" "${c#*|}"
  check "the Kubernetes Secret changes during the wait ($s): no secret returned, says so" bash -c \
    '[[ -z "$1" ]] && grep -q "is not the same in ConfigMap" "$2"' _ "$(out)" "$WORK/reg.err"
done
fresh late-always; STUB_LATE_CHANGE=always check "a change every time Dex starts: an error" refused app "$NEW"
check "a change every time Dex starts: five attempts, no secret returned, says that Dex may run an older configuration" \
  bash -c '[[ "$1" == 5/ ]] && grep -q "Dex may run an older configuration" "$2"' _ "$(restarts)/$(out)" "$WORK/reg.err"
fresh late-read; STUB_READ_FAIL=late check "the configuration cannot be read after the wait: an error" refused app "$NEW"
check "the configuration cannot be read after the wait: no secret returned" test -z "$(out)"

echo "-- no secret in arguments, traces or files"
mkdir "$WORK/argv" # stand-ins that log their arguments and run the real tool
for t in yq jq base64 openssl; do
  printf '#!/bin/bash\nprintf "%%s\\n" "%s $*" >>"$STUB_LOG"\nexec %q "$@"\n' "$t" "$(command -v "$t")" >"$WORK/argv/$t"
  chmod +x "$WORK/argv/$t"
done
# mktemp of macOS prefers the user's own temporary directory to $TMPDIR; here every file goes to $TMPDIR.
printf '#!/bin/bash\nexec %q "$TMPDIR/file.XXXXXX"\n' "$(command -v mktemp)" >"$WORK/argv/mktemp"; chmod +x "$WORK/argv/mktemp"
clean() { # clean <file or directory>: holds none of the secrets, as they are or in base64
  local s; for s in "$(out)" secret-in-dex stored-in-k8s; do
    [[ -z "$s" ]] || ! grep -rqF -e "$s" -e "$(printf %s "$s" | base64 | tr -d '\n')" "$1" || return 1
  done
}
newtmp() { T=$(mktemp -d "$WORK/tmp.XXXXXX"); }
nofiles() { [[ -z "$(ls -A "$T")" ]]; }
traced() { # traced <client> <uri> [default]: under bash -x, for a caller with an EXIT and a TERM trap
  # (default: no TERM trap); temporary files go to $T
  TMPDIR=$T PATH="$WORK/argv:$PATH" exec bash -x -euo pipefail -c '
    source "$1/tools/provision-common.sh"
    trap "echo caller-exit >&2" EXIT; [[ "$4" == default ]] || trap "echo caller-term >&2; exit 143" TERM
    provision::dex_register_client "$2" "$2" "$3"
    : tracing-is-back' _ "$REPO" "$1" "$2" "${3:-}" >"$WORK/reg.out" 2>"$WORK/reg.err" </dev/null
}
for c in "argocd $URI" "argocd $NEW" "bare $BARE/other" "app $NEW"; do
  id=${c% *} uri=${c#* } name="${c%% *} ${c##*/}"; fresh "trace-$id-${uri##*/}"
  [[ "$id" == app ]] || printf stored-in-k8s >"$STUB_STATE/secrets/dex-client-$id"
  newtmp; (traced "$id" "$uri") || true
  check "$name: returns a secret" test -n "$(out)"
  check "$name: none in the bash -x output" clean "$WORK/reg.err"
  check "$name: none in an argument" clean "$STUB_LOG"
  check "$name: no file left" nofiles
  check "$name: tracing is on again, the caller's EXIT trap runs" \
    bash -c 'grep -q "^+ : tracing-is-back" "$1" && grep -qx caller-exit "$1"' _ "$WORK/reg.err"
done
for kind in Secret ConfigMap; do
  fresh "left-$kind"; newtmp; (STUB_APPLY_FAIL=$kind traced app "$NEW") || true
  check "$kind rejected: no file left" nofiles
  check "$kind rejected: none in the bash -x output" clean "$WORK/reg.err"
  for how in default caller; do
    fresh "term-$kind-$how"; newtmp
    (STUB_APPLY_HANG=$kind traced app "$NEW" "$how") & pid=$!
    for _ in $(seq 100); do [[ ! -e "$STUB_STATE/hanging" ]] || break; sleep 0.1; done
    kill -TERM "$pid" 2>/dev/null || true; rc=0; wait "$pid" 2>/dev/null || rc=$?
    check "SIGTERM during the $kind apply ($how trap): ends with 143" test "$rc" = 143
    [[ "$how" == default ]] || check "SIGTERM during the $kind apply: the caller's trap runs" grep -qx caller-term "$WORK/reg.err"
    check "SIGTERM during the $kind apply ($how trap): no file left" nofiles
  done
done

echo
echo "== 2. argocd.sh against stubs"
fresh full; argocd full
check "runs while old pods are still listed" test "$(cat "$WORK/full.rc")" = 0
check "Dex is reported ready" grep -q "Dex is running and ready" "$WORK/full.out"
check "validation passed" grep -q "All validations passed" "$WORK/full.out"
fresh stuck; STUB_ROLLOUT_FAIL=argocd-server argocd stuck
check "a server rollout that never finishes: exits non-zero and says so" \
  bash -c '[[ "$1" != 0 ]] && grep -q "Argo CD server not ready" "$2"' _ "$(cat "$WORK/stuck.rc")" "$WORK/stuck.out"
fresh noserver; STUB_NO_REPLICAS=argocd-server argocd noserver
check "a server with zero replicas: exits non-zero and says so" \
  bash -c '[[ "$1" != 0 ]] && grep -q "Argo CD server not ready" "$2"' _ "$(cat "$WORK/noserver.rc")" "$WORK/noserver.out"
for kind in Secret ConfigMap; do
  fresh "full-$kind"; STUB_APPLY_FAIL=$kind argocd "full-$kind"
  check "the Dex client's $kind is rejected: exits non-zero before Argo CD is touched" bash -c \
    '[[ "$1" != 0 ]] && ! grep -q "validations passed" "$2" && ! grep -q "upgrade --install" "$3"' _ "$(cat "$WORK/full-$kind.rc")" "$WORK/full-$kind.out" "$STUB_LOG"
done
for c in "other|other" "none|" "newline|secret-in-dex"$'\n'; do
  tag=oidc-${c%%|*}; fresh "$tag"; STUB_ARGOCD_OIDC=${c#*|} argocd "$tag"
  check "argocd-secret has another secret than Dex (${c%%|*}): exits non-zero" bash -c \
    '[[ "$1" != 0 ]] && ! grep -q "validations passed" "$2"' _ "$(cat "$WORK/$tag.rc")" "$WORK/$tag.out"
done
for c in argocd end; do
  fresh "nocompare-$c"; STUB_READ_FAIL=$c argocd "nocompare-$c"
  check "the client secret of Argo CD or Dex cannot be read ($c): exits non-zero, says that, and not that it is another" bash -c \
    '[[ "$1" != 0 ]] && grep -q "Could not compare argocd-secret" "$2" && ! grep -qE "SSO login fails|validations passed" "$2"' _ "$(cat "$WORK/nocompare-$c.rc")" "$WORK/nocompare-$c.out"
done
fresh enddrop; STUB_END_DROP=1 argocd enddrop
check "Dex has no client argocd any more: exits non-zero, says that SSO login fails" bash -c \
  '[[ "$1" != 0 ]] && grep -q "SSO login fails" "$2" && ! grep -q "Could not compare" "$2"' _ "$(cat "$WORK/enddrop.rc")" "$WORK/enddrop.out"
check "another secret or none is still called that" bash -c 'grep -q "SSO login fails" "$1" && grep -q "SSO login fails" "$2"' _ "$WORK/oidc-other.out" "$WORK/oidc-none.out"
fresh xtrace; bash -x "$REPO/tools/k3s/argocd.sh" fake >"$WORK/xtrace.out" 2>&1 </dev/null || true
check "bash -x: runs to the end, without the client secret in the output" bash -c \
  'grep -q "All validations passed" "$1" && ! grep -qF -e secret-in-dex -e "$2" "$1"' _ "$WORK/xtrace.out" "$(printf secret-in-dex | base64)"
fresh nodexpod; STUB_NO_REPLICAS=dex argocd nodexpod
check "Dex with zero replicas: not reported ready" \
  bash -c '! grep -q "Dex is running and ready" "$1" && grep -q "Dex is deployed but not ready" "$1"' _ "$WORK/nodexpod.out"
fresh nodex; STUB_ROLLOUT_FAIL=dex argocd nodex
check "Dex not ready: a warning, the run goes on" \
  bash -c '[[ "$1" == 0 ]] && grep -q "Dex is deployed but not ready" "$2"' _ "$(cat "$WORK/nodex.rc")" "$WORK/nodex.out"
for tag in nodex nodexpod; do
  check "$tag: not 'all validations passed', and the last lines say that Dex is not ready" \
    bash -c '! grep -q "All validations passed" "$1" && tail -3 "$1" | grep -q "Dex is NOT ready"' _ "$WORK/$tag.out"
done
check "Dex ready: the last lines do not say otherwise" bash -c '! grep -q "NOT ready" "$1"' _ "$WORK/full.out"
harbor() { # harbor <Deployment without replicas>: the validation of harbor.sh and its last line, everything else in order
  STUB_NO_REPLICAS=$1 bash -euo pipefail -c '
    source "$1/tools/provision-common.sh"; info() { echo "$*"; }; warn() { echo "$*"; }; log() { :; }; sleep() { :; }
    kubectl() { case "$*" in *availableReplicas*|*"rollout status"*) command kubectl "$@" ;; *"secret harbor-robot-runner"*) echo "{\"kind\":\"Secret\",\"data\":{\"username\":\"cm9ib3Q=\",\"password\":\"cHc=\"}}" ;; *) printf True ;; esac; }
    NAMESPACE_SSO=sso NAMESPACE_HARBOR=harbor HARBOR_HOST="" DEX_READY=true
    source "$2"; validate_deployment; eval "$(tail -1 "$1/tools/k3s/harbor.sh")"' _ "$REPO" "$WORK/harbor.sh" 2>&1
}
sed -n '/^validate_deployment() {/,/^}/p' "$REPO/tools/k3s/harbor.sh" >"$WORK/harbor.sh"
fresh harbor; harbor none >"$WORK/harbor.ok" || true; harbor dex >"$WORK/harbor.nodex" || true
check "harbor.sh, Dex ready: all validations passed" bash -c 'grep -q "All validations passed" "$1" && ! grep -q "NOT ready" "$1"' _ "$WORK/harbor.ok"
check "harbor.sh, Dex not ready: not 'all validations passed', the last lines say so" \
  bash -c '! grep -q "All validations passed" "$1" && tail -3 "$1" | grep -q "Dex is NOT ready"' _ "$WORK/harbor.nodex"

echo "== 3. Helm values"
V="$WORK/full/values.yaml"
check "top-level keys are the chart's" test "$(yq 'keys | sort | join(" ")' "$V")" = \
  "applicationSet commitServer configs controller dex global notifications redis repoServer server"
check "the repo server has its git settings" \
  test "$(yq '[.repoServer.env[].name] | join(" ")' "$V")" = "ARGOCD_GIT_USE_SSH_AGENT GIT_SSH_COMMAND"
check "the Dex client secret reaches the values" test "$(yq '.configs.secret.extra."oidc.default.clientSecret"' "$V")" = secret-in-dex
n=0
for v in 'back\slash\n' 'quo"te' '$HOME `id` $(id)' ': # {' 0123 'é'; do
  n=$((n+1)); fresh "odd$n"; S=$v yq -i '.staticClients[0].secret = strenv(S)' "$STUB_STATE/dex-config.yaml"
  STUB_WEBHOOK=$v argocd "odd$n"
  check "secrets '$v': runs, and both reach the values as they are" test "$(cat "$WORK/odd$n.rc") $(yq -o=json "$STUB_STATE/values.yaml" |
    jq --arg v "$v" '.configs.secret | .extra."oidc.default.clientSecret" == $v and .githubSecret == $v')" = "0 true"
done
fresh noencode; broken jq env.DEX_CLIENT_SECRET; PATH="$WORK/shims:$PATH" argocd noencode
check "a secret that cannot be encoded: exits non-zero before Argo CD is touched" bash -c \
  '[[ "$1" != 0 ]] && ! grep -q "upgrade --install" "$2"' _ "$(cat "$WORK/noencode.rc")" "$STUB_LOG"
for v in ARGOCD_WEBHOOK_SECRET DEX_CLIENT_SECRET; do # the right output and then a failure
  fresh "late-$v"
  printf '#!/bin/bash\n%q "$@"; rc=$?\n[[ "$*" != "-n env.%s" ]] || exit 5\nexit $rc\n' "$(command -v jq)" "$v" >"$WORK/shims/jq"
  PATH="$WORK/shims:$PATH" argocd "late-$v"
  check "jq fails after it has printed $v: exits non-zero before Argo CD is touched" bash -c \
    '[[ "$1" != 0 ]] && ! grep -q "upgrade --install" "$2"' _ "$(cat "$WORK/late-$v.rc")" "$STUB_LOG"
done

echo "== 4. lint"
if [[ -n "$HELM" ]]; then
  "$HELM" template dex "$REPO/charts/dex" --set ingress.host=dex.fake.example.com \
    --set config.issuer=https://dex.fake.example.com --set config.github.clientID=x --set config.github.clientSecret=x --set config.github.org=fake-org >"$WORK/dex.yaml" 2>"$WORK/dex.err" || cat "$WORK/dex.err"
  check "the Dex chart labels its pods app.kubernetes.io/name=dex, not app=dex" \
    test "$(yq 'select(.kind == "Deployment") | .spec.template.metadata.labels | .["app.kubernetes.io/name"] + "/" + (.app // "none")' "$WORK/dex.yaml")" = dex/none
else
  echo "skip  Dex chart labels (no helm)"
fi
check "no script selects pods by app=dex" bash -c '! grep -rnE -- "(-l|--selector)[ =]*[\"'\'']?app=dex" "$1/tools" --include="*.sh"' _ "$REPO"
check "no yq expression uses jq's empty" bash -c '! grep -rnE "yq .*// *empty" "$1/tools" --include="*.sh" | grep -v "jq .*// *empty"' _ "$REPO"

echo "== 5. identity.sh: cert-manager pod count"
sed -n '/^validate_deployment() {/,/^}/p' "$REPO/tools/k3s/identity.sh" >"$WORK/validate.sh"
pods() { # pods <Ready statuses> [exit code of the read]: the count line validate_deployment prints for these cert-manager pods, and its last line
  STATUSES=$1 READ_RC=${2:-0} bash -euo pipefail -c '
    info() { echo "$*"; }; warn() { echo "$*"; }; log() { :; }
    kubectl() { case "$*" in
      "get clusterissuer"*) echo True ;;
      *metadata.name*) for s in $STATUSES; do echo "pod $s"; done; return "$READ_RC" ;;
      *jsonpath*) printf %s "$STATUSES"; return "$READ_RC" ;; # the two reads of an earlier version
      *--no-headers*) for s in $STATUSES; do echo "pod $s"; done; return "$READ_RC" ;; esac; }
    source "$1"
    NAMESPACE_CERT_MANAGER=cert-manager SKIP_CERT_MANAGER=false SKIP_DEX=true SKIP_POMERIUM=true
    validate_deployment' _ "$WORK/validate.sh" 2>&1 | grep -A9 "cert-manager pods"
}
check "none ready: one number, not two lines" grep -q "pods ready: 0/2$" <<<"$(pods "False False")"
check "no pods: 0/0 is not ready" grep -q "✗ cert-manager pods ready: 0/0$" <<<"$(pods "")"
check "all ready" grep -q "✓ cert-manager pods ready: 2/2$" <<<"$(pods "True True")"
check "one of two ready: not ready" grep -q "✗ cert-manager pods ready: 1/2$" <<<"$(pods "True False")"
check "a read that prints ready pods and then fails: not ready" bash -c '[[ "$1" == *"✗ cert-manager pods"* && "$1" != *"✓ cert-manager pods"* ]]' _ "$(pods "True True" 1)"
dexready() { # dexready <available replicas> [rollout exit code]: what validate_deployment says of Dex
  AVAILABLE=$1 ROLLOUT=${2:-0} bash -euo pipefail -c '
    source "$1"
    info() { echo "$*"; }; warn() { echo "$*"; }; log() { :; }
    kubectl() { case "$*" in *"rollout status"*) return "$ROLLOUT" ;; *availableReplicas*) printf %s "$AVAILABLE" ;; esac; }
    source "$2"
    NAMESPACE_SSO=sso SKIP_CERT_MANAGER=true SKIP_DEX=false SKIP_POMERIUM=true
    validate_deployment' _ "$REPO/tools/provision-common.sh" "$WORK/validate.sh" 2>&1 | grep -E "Dex (is|not) ready"
}
check "Dex with one replica: ready" grep -q "✓ Dex is ready" <<<"$(dexready 1)"
for n in "" 0; do check "Dex with zero replicas ('$n'): not ready" grep -q "✗ Dex not ready" <<<"$(dexready "$n")"; done
check "Dex in a rollout that does not finish: not ready" grep -q "✗ Dex not ready" <<<"$(dexready 1 1)"
sed -n '/^wait_until_ready() {/,/^}/p' "$REPO/tools/k3s/identity.sh" >"$WORK/wait.sh"
waits() { # waits <cert-manager pods> <sso pods>: wait_until_ready, one look; a pod is a list of its containers' ready values, or null
  CM=$1 SSO=$2 bash -euo pipefail -c '
    info() { :; }; warn() { :; }; sleep() { exit 9; }
    kubectl() { local p=$CM; [[ "$2" != sso ]] || p=$SSO; case "$*" in
      "get ns "*) ;;
      *metadata.name*) jq -r "map(\"pod\") | join(\" \")" <<<"$p" ;;
      *"-o json") jq "{items: map({status: (if . == null then {phase: \"Pending\"} else {containerStatuses: map({ready: .})} end)})}" <<<"$p" ;; esac; }
    source "$1"
    NAMESPACE_CERT_MANAGER=cert-manager NAMESPACE_SSO=sso SKIP_CERT_MANAGER=false SKIP_DEX=false SKIP_POMERIUM=false DEX_HOST=""
    wait_until_ready 0' _ "$WORK/wait.sh"
}
notyet() { local rc=0; waits "$@" || rc=$?; [[ "$rc" == 1 ]]; }
check "wait_until_ready: all containers ready" waits '[[true], [true, true]]' '[[true]]'
for p in '[[true], null]' '[null]' '[[true], []]' '[[true, false]]' '[]'; do
  check "wait_until_ready: cert-manager pods $p are not ready" notyet "$p" '[[true]]'
  check "wait_until_ready: sso pods $p are not ready" notyet '[[true]]' "$p"
done
sed -n '/^quick_check_pods() {/,/^}/p; /^quick_checks() {/,/^}/p' "$REPO/tools/k3s/identity.sh" >"$WORK/quick.sh"
quick() { # quick <sso pods, as for waits> [exit code of kubectl]: what quick_checks says of the sso pods
  SSO=$1 READ_RC=${2:-0} bash -euo pipefail -c '
    info() { echo "$*"; }; warn() { echo "$*"; }; log() { :; }
    kubectl() { case "$*" in
      "get ns "*) return 0 ;;
      *metadata.name*) jq -r "map(\"pod\") | join(\" \")" <<<"$SSO" ;;
      *"-o json") jq "{items: map({status: (if . == null then {phase: \"Pending\"} else {containerStatuses: map({ready: .})} end)})}" <<<"$SSO" ;; esac; return "$READ_RC"; }
    source "$1"
    NAMESPACE_SSO=sso SKIP_CERT_MANAGER=true SKIP_DEX=false SKIP_POMERIUM=false DEX_HOST=""
    quick_checks; echo went-on' _ "$WORK/quick.sh" 2>&1
}
for c in '[[true], [true, true]]|✓ sso pods Ready: 2/2' '[[true], null]|✗ sso pods Ready: 1/2' '[null]|✗ sso pods Ready: 0/1' '[[true], []]|✗ sso pods Ready: 1/2' \
  '[[true, false]]|✗ sso pods Ready: 0/1' '[]|✗ No pods found in namespace sso'; do
  check "quick_checks: pods ${c%%|*}: '${c#*|}'" test "$(quick "${c%%|*}")" = "  ${c#*|}"$'\n'went-on
done
for p in '[[true]]' '[]'; do
  check "quick_checks: a read that prints $p and then fails: no count, no tick, and the run goes on" bash -c \
    '[[ "$1" == *"could not read them"*went-on && "$1" != *✓* && "$1" != */* && "$1" != *"No pods"* ]]' _ "$(quick "$p" 1)"
done

echo "== 6. failed reads, and secrets under bash -x"
mkdir "$WORK/fast"; printf '#!/bin/bash\n' >"$WORK/fast/sleep"; chmod +x "$WORK/fast/sleep"
run() { # run <tag> <script> [argument...]: that script of tools/k3s; output in $WORK/<tag>.out, exit code in .rc
  local tag=$1 script=$2 rc=0; shift 2
  (unset HARBOR_ADMIN_PASSWORD; CF_API_TOKEN=${CF-cf-marker} PATH="$WORK/fast:$PATH" bash ${X:+-x} "$REPO/tools/k3s/$script.sh" fake "$@") \
    >"$WORK/$tag.out" 2>&1 </dev/null || rc=$?
  echo "$rc" >"$WORK/$tag.rc"
}
rc() { cat "$WORK/$1.rc"; }
called() { grep -qF -e "$1" "$STUB_LOG"; }
stopped() { # stopped <tag> <message> <call that must not follow>
  [[ "$(rc "$1")" != 0 ]] && grep -qF -e "$2" "$WORK/$1.out" && ! called "$3" && ! grep -q "All validations passed" "$WORK/$1.out"
}
value() { yq "$1" "$STUB_STATE/values.yaml"; }
release() { # release <name> <namespace> [status]: a record of Helm
  printf '[{"name":"%s","namespace":"%s","status":"%s","chart":"%s-1.0.0"}]' "$1" "$2" "${3:-deployed}" "$1"
}
none() { # none <file> <marker...>: holds no marker, as it is or in base64
  local f=$1 m; shift
  for m in "$@"; do ! grep -qF -e "$m" -e "$(printf %s "$m" | base64 | tr -d '\n')" "$f" || return 1; done
}
oauth() { yq -i '.stringData += {"githubClientID": "client-id", "githubClientSecret": "github-marker"}' \
  "$INFRA_ENVS_ROOT/fake/secrets.plain/github-oauth-credentials.yaml"; }

for how in timeout forbidden; do
  fresh "a-oauth-$how"; STUB_READ="secret github-oauth-credentials" STUB_READ_IS=$how run "a-oauth-$how" argocd
  check "argocd.sh, github-oauth-credentials cannot be read ($how): stops, names it, does not write it" bash -c '[[ "$1" == yes0 ]]' _ \
    "$(stopped "a-oauth-$how" "Secret argocd/github-oauth-credentials" "upgrade --install" && echo yes)$(writes Secret/github-oauth-credentials)"
  fresh "a-hook-$how"; STUB_READ="secret argocd-secret" STUB_READ_IS=$how run "a-hook-$how" argocd
  check "argocd.sh, the webhook secret cannot be read ($how): stops, names it, installs nothing" \
    stopped "a-hook-$how" "Secret argocd/argocd-secret" "helm upgrade"
  fresh "a-helm-$how"; STUB_HELM_LIST=$how run "a-helm-$how" argocd
  check "argocd.sh, helm list fails ($how): stops, says so, installs nothing" \
    stopped "a-helm-$how" "Could not read the Helm releases in argocd" "helm upgrade"
done
fresh a-absent; STUB_READ="secret github-oauth-credentials" STUB_READ_IS=absent run a-absent argocd
check "argocd.sh, no github-oauth-credentials: written once" test "$(rc a-absent)$(writes Secret/github-oauth-credentials)" = 01
check "argocd.sh, no release: a first installation" bash -c '[[ "$1" == yes ]] && ! grep -qE "upgrade .*reuse-values" "$2"' _ "$(called "upgrade --install argocd" && echo yes)" "$STUB_LOG"
fresh a-nohook; STUB_READ="secret argocd-secret -o json" STUB_READ_IS=absent run a-nohook argocd
check "argocd.sh, no argocd-secret: a new webhook secret reaches the values" bash -c '[[ "$1" =~ ^0[0-9a-f]{40}$ ]]' _ "$(rc a-nohook)$(value .configs.secret.githubSecret)"
for st in pending-upgrade pending-install failed; do
  fresh "a-$st"; STUB_HELM_LIST=$(release argocd argocd "$st") run "a-$st" argocd
  check "argocd.sh, the release is there as $st: not a first installation, its values are kept" grep -qE "upgrade --install argocd .*--(reset-then-)?reuse-values" "$STUB_LOG"
done
for c in 'no status|[{"name":"argocd","namespace":"argocd","chart":"argocd-1.0.0"}]' 'an empty status|[{"name":"argocd","namespace":"argocd","status":"","chart":"argocd-1.0.0"}]' \
  'no JSON|Error' 'half a list|[{"name":"argocd"' 'no list|{"name":"argocd"}'; do
  tag="a-record-${c%%|*}" tag=${tag// /-}; fresh "$tag"; STUB_HELM_LIST=${c#*|} run "$tag" argocd
  check "argocd.sh, helm list answers with ${c%%|*}: stops, says so, installs nothing" stopped "$tag" "Could not read the Helm releases in argocd" "helm upgrade"
done
fresh a-nokey; STUB_LACKS=argocd-secret/webhook.github.secret run a-nokey argocd
check "argocd.sh, argocd-secret has no webhook secret: stops, names the key, installs nothing" \
  stopped a-nokey "Secret argocd/argocd-secret is there, but has no usable value for: webhook.github.secret" "helm upgrade"
fresh a-there; STUB_WEBHOOK=webhook-marker STUB_THERE="secret/github-oauth-credentials" STUB_HELM_LIST=$(release argocd argocd) run a-there argocd
check "argocd.sh, all of it there: the OAuth Secret is not written, the webhook secret stays, an upgrade that keeps the values" bash -c \
  '[[ "$1" == "0 0 webhook-marker" ]] && grep -qE "upgrade --install argocd .*--(reset-then-)?reuse-values" "$2"' _ \
  "$(rc a-there) $(writes Secret/github-oauth-credentials) $(value .configs.secret.githubSecret)" "$STUB_LOG"
check "argocd.sh: the repository Secret has the App's key" test \
  "$(yq -N 'select(.metadata.name == "repo-argocd-infra") | .stringData | .type + " " + .githubAppID + " " + .githubAppPrivateKey' "$STUB_LOG.applied" | xargs)" = "git 1 not-a-key"
fresh a-x; newtmp; X=1 STUB_WEBHOOK=webhook-marker STUB_PULL=robot/pull-marker STUB_THERE=ns/argocd TMPDIR=$T PATH="$WORK/argv:$PATH" run a-x argocd
check "argocd.sh, bash -x: runs to the end, traced" bash -c '[[ "$1" == 0 ]] && grep -q "All validations passed" "$2" && grep -q "^+ " "$2"' _ "$(rc a-x)" "$WORK/a-x.out"
check "argocd.sh, bash -x: webhook secret, App key, client secret and the pull robot's password not in the output" none "$WORK/a-x.out" webhook-marker not-a-key secret-in-dex pull-marker
check "argocd.sh, bash -x: none of them in an argument" none "$STUB_LOG" webhook-marker not-a-key secret-in-dex pull-marker
check "argocd.sh: the repository Secret for the charts has the pull robot's password" test \
  "$(yq -N 'select(.metadata.name == "repo-harbor-charts") | .stringData | .username + " " + .password' "$STUB_LOG.applied")" = "robot pull-marker"
fresh a-reject; STUB_APPLY_FAIL=github-app-credentials run a-reject argocd
check "argocd.sh, the App's Secret is rejected: stops, without the key in the message" bash -c \
  '[[ "$1" != 0 ]] && grep -q "github-app-credentials" "$2" && ! grep -q not-a-key "$2"' _ "$(rc a-reject)" "$WORK/a-reject.out"
# A command that prints all of a Secret and then fails: what it printed is not applied.
mkdir "$WORK/breaking"
for c in yq jq; do
  printf '#!/bin/bash\n%s "$@"; rc=$?\n[[ -z "${BREAK:-}" || "${0##*/} $*" != $BREAK ]] || exit 1\nexit "$rc"\n' "$(command -v "$c")" >"$WORK/breaking/$c"
done
chmod +x "$WORK/breaking/"*
for c in 'github-app-credentials|yq eval .metadata.namespace*"github-app-credentials"*' \
  'github-oauth-credentials|yq eval .metadata.namespace*"github-oauth-credentials"*' 'repo-argocd-infra|jq *"repo-argocd-infra"*'; do
  name=${c%%|*}; fresh "a-broken-$name"; BREAK=${c#*|} STUB_READ="secret github-oauth-credentials" STUB_READ_IS=absent PATH="$WORK/breaking:$PATH" run "a-broken-$name" argocd
  check "argocd.sh, making $name prints it and fails: stops, names it, does not apply it" bash -c '[[ "$1" != 0 && "$2" == 0 ]] && grep -q "$3.* not applied" "$4"' _ \
    "$(rc "a-broken-$name")" "$(writes "Secret/$name")" "$name" "$WORK/a-broken-$name.out"
done
for how in timeout forbidden; do
  fresh "a-pull-$how"; STUB_THERE=ns/argocd STUB_READ="secret harbor-node-pull" STUB_READ_IS=$how run "a-pull-$how" argocd
  check "argocd.sh, harbor-node-pull cannot be read ($how): fails, names it, does not call it absent" bash -c \
    '[[ "$1" != 0 ]] && grep -q "Secret harbor/harbor-node-pull" "$2" && ! grep -qE "No harbor/harbor-node-pull|All validations passed" "$2"' _ "$(rc "a-pull-$how")" "$WORK/a-pull-$how.out"
done
fresh a-nopull; STUB_THERE=ns/argocd run a-nopull argocd
check "argocd.sh, no harbor-node-pull: says so, and the run goes on to its end" bash -c \
  '[[ "$1" == 0 ]] && grep -q "No harbor/harbor-node-pull" "$2" && grep -q "All validations passed" "$2"' _ "$(rc a-nopull)" "$WORK/a-nopull.out"
for c in "first|[]" "upgrade|$(release argocd argocd)"; do
  tag=a-helmfail-${c%%|*}; fresh "$tag"; STUB_HELM_FAIL=1 STUB_WEBHOOK=webhook-marker STUB_HELM_LIST=${c#*|} run "$tag" argocd
  check "argocd.sh, helm upgrade fails (${c%%|*}): stops with Helm's exit code, without the values that Helm quotes" bash -c \
    '[[ "$1" != 0 && "$3" == yes ]] && grep -q "Helm failed (exit 1)" "$2" && ! grep -q "All validations passed" "$2"' _ \
    "$(rc "$tag")" "$WORK/$tag.out" "$(none "$WORK/$tag.out" webhook-marker secret-in-dex && echo yes)"
done

harborclient() { yq -i '.staticClients += {"id": "harbor", "name": "Harbor", "secret": "harbor-marker", "redirectURIs": ["https://harbor.fake.example.com/c/oidc/callback"]}' \
  "$STUB_STATE/dex-config.yaml"; annotated; }
for how in timeout forbidden; do
  fresh "h-pw-$how"; harborclient; STUB_READ="secret harbor-core" STUB_READ_IS=$how run "h-pw-$how" harbor
  check "harbor.sh, harbor-core cannot be read ($how): stops, names it, installs nothing" stopped "h-pw-$how" "Secret harbor/harbor-core" "helm upgrade"
  check "harbor.sh, harbor-core cannot be read ($how): no password generated" bash -c '! grep -q "generating random" "$1"' _ "$WORK/h-pw-$how.out"
  fresh "h-helm-$how"; harborclient; STUB_HARBOR_ADMIN=admin-marker STUB_HELM_LIST=$how run "h-helm-$how" harbor
  check "harbor.sh, helm list fails ($how): stops, says so, no first installation" stopped "h-helm-$how" "Could not read the Helm releases in harbor" "helm upgrade"
  fresh "h-tls-$how"; harborclient; STUB_READ="secret harbor-ingress" STUB_READ_IS=$how run "h-tls-$how" harbor
  check "harbor.sh, the TLS Secret cannot be read ($how): stops, names it, installs nothing" stopped "h-tls-$how" "Secret harbor/harbor-ingress" "helm upgrade"
done
fresh h-nokey; harborclient; STUB_HARBOR_ADMIN=admin-marker STUB_LACKS=harbor-core/HARBOR_ADMIN_PASSWORD run h-nokey harbor
check "harbor.sh, harbor-core has no admin password: stops, names the key, generates none, installs nothing" bash -c '[[ "$1" == yes ]] && ! grep -q "generating random" "$2"' _ \
  "$(stopped h-nokey "Secret harbor/harbor-core is there, but has no usable value for: HARBOR_ADMIN_PASSWORD" "helm upgrade" && echo yes)" "$WORK/h-nokey.out"
fresh h-new; harborclient; STUB_READ="secret harbor-core" STUB_READ_IS=absent run h-new harbor
check "harbor.sh, no harbor-core, no release: a first installation with a new password" bash -c \
  '[[ ${#1} == 44 ]] && grep -q "upgrade --install harbor" "$2" && ! grep -q -- "--reuse-values" "$2"' _ "$(value .harborAdminPassword)" "$STUB_LOG"
fresh h-x; harborclient; newtmp
ready() { # ready <tag> [bash option]: harbor.sh on a Harbor with an admin password, its robots, a certificate and a release
  # HARBOR_PRIVATE_PROJECTS=false: the step on the nodes needs ssh
  STUB_HARBOR_ADMIN=admin-marker STUB_PULL=robot/pull-marker STUB_RUNNER_ROBOT='robot$runner/runner-marker' HARBOR_PRIVATE_PROJECTS=false \
    STUB_THERE="secret/harbor-ingress ns/argocd" STUB_HELM_LIST=$(release harbor harbor) run "$1" harbor
}
X=1 TMPDIR=$T PATH="$WORK/argv:$PATH" ready h-x
check "harbor.sh, all of it there, bash -x: runs to its end" bash -c '[[ "$1" == 0 ]] && grep -q "Registry provisioning completed" "$2"' _ "$(rc h-x)" "$WORK/h-x.out"
check "harbor.sh, all of it there: the password stays, an upgrade that keeps the values and the certificate" bash -c \
  '[[ "$1" == admin-marker ]] && grep -q "upgrade .*harbor .*--reuse-values" "$2" && grep -q "annotate secret harbor-ingress" "$2"' _ "$(value .harborAdminPassword)" "$STUB_LOG"
check "harbor.sh: Dex's client secret reaches Harbor's configuration" test \
  "$(jq -r '.oidc_client_secret + " " + .oidc_endpoint + " " + .oidc_admin_group' "$STUB_STATE/oidc.json")" = "harbor-marker https://dex.fake.example.com fake-org:admins"
check "harbor.sh, bash -x: traced, without the client secret, the admin password and those of the robots" bash -c 'grep -q "^+ " "$1" && [[ "$2" == yes ]]' _ \
  "$WORK/h-x.out" "$(none "$WORK/h-x.out" harbor-marker admin-marker pull-marker runner-marker && echo yes)"
check "harbor.sh, bash -x: none of them in an argument" none "$STUB_LOG" harbor-marker admin-marker pull-marker runner-marker
for c in "HTTP 500|500 {}" "no answer|000 " "no JSON|200 <html>" "no auth_mode|200 {}"; do
  tag="h-info-${c%%|*}" tag=${tag// /-}; fresh "$tag"; harborclient; STUB_SYSTEMINFO=${c#*|} ready "$tag"
  code=${c#*|} code=${code%% *}
  check "harbor.sh, /systeminfo answers with ${c%%|*}: stops, says so, leaves Harbor's configuration as it is" stopped "$tag" \
    "GET /api/v2.0/systeminfo answered HTTP $code" "/api/v2.0/configurations"
done
fresh h-helmfail; harborclient; STUB_HELM_FAIL=1 ready h-helmfail
check "harbor.sh, helm upgrade fails: stops with Helm's exit code, without the values that Helm quotes" bash -c \
  '[[ "$1" != 0 && "$3" == yes ]] && grep -q "Helm failed (exit 1)" "$2" && ! grep -q "provisioning completed" "$2"' _ \
  "$(rc h-helmfail)" "$WORK/h-helmfail.out" "$(none "$WORK/h-helmfail.out" admin-marker && echo yes)"
fresh h-oidc; harborclient; STUB_CONFIG_CODE=500 ready h-oidc
check "harbor.sh, Harbor refuses the OIDC configuration: stops with the HTTP status, without the client secret that Harbor quotes" bash -c \
  '[[ "$1" != 0 && "$3" == yes ]] && grep -q "configurations answered HTTP 500" "$2"' _ \
  "$(rc h-oidc)" "$WORK/h-oidc.out" "$(none "$WORK/h-oidc.out" harbor-marker && echo yes)"
sed -n '/^ensure_node_pull_credentials() {/,/^}/p; /^ensure_private_projects() {/,/^}/p; /^http_[a-z]*() {/,/}$/p' "$REPO/tools/k3s/harbor.sh" >"$WORK/pull.sh"
pull() { # pull <tag> <function> [argument]: that function of harbor.sh; the calls to Harbor's API go to $STUB_LOG.
  # ROBOTS: what its list of robots answers, body and code (default: none); VALID: what a login with a credential
  # says: 0 accepted, 1 refused, 2 no answer (default: only robot/pull-marker is accepted)
  local rc=0
  bash -euo pipefail -c '
    source "$1/tools/provision-common.sh"; info() { echo "$*"; }; warn() { echo "$*"; }; err() { echo "$*"; }
    harbor_api() { echo "api $*" >>"$STUB_LOG"; case "$1 $2" in "GET /robots"*) printf "%b" "${ROBOTS-[]\n200}" ;; *) printf "[]\n500" ;; esac; }
    pull_credential_valid() { [[ -z "${VALID:-}" ]] || return "$VALID"; [[ "$1/$2" == robot/pull-marker ]]; }
    ENVS_ROOT=$INFRA_ENVS_ROOT ENV_NAME=fake NAMESPACE_HARBOR=harbor NAMESPACE_ARGOCD=argocd NODE_PULL_SECRET=harbor-node-pull NODE_PULL_ROBOT=node-pull
    HARBOR_PRIVATE_PROJECTS=true HARBOR_PRIVATE_PROJECT_NAMES=(library)
    source "$2"; shift 2; "$@"' _ "$REPO" "$WORK/pull.sh" "$2" ${3:+"$3"} >"$WORK/$1.out" 2>&1 || rc=$?
  echo "$rc" >"$WORK/$1.rc"
}
for how in timeout forbidden; do
  fresh "p-node-$how"; STUB_READ="secret harbor-node-pull" STUB_READ_IS=$how pull "p-node-$how" ensure_node_pull_credentials
  check "harbor.sh, harbor-node-pull cannot be read ($how): stops, names it, asks Harbor for no robot" stopped "p-node-$how" "Secret harbor/harbor-node-pull" "api "
  for c in "ns argocd|namespace argocd" "secret repo-harbor-charts|Secret argocd/repo-harbor-charts"; do
    fresh "p-${c%% *}-$how"; STUB_READ=${c%%|*} STUB_READ_IS=$how STUB_THERE="ns/argocd secret/repo-harbor-charts" pull "p-${c%% *}-$how" ensure_private_projects 0
    check "harbor.sh, ${c#*|} cannot be read ($how): no project made private, names it" stopped "p-${c%% *}-$how" "${c#*|}" "api "
  done
done
fresh p-absent; STUB_READ="secret harbor-node-pull" STUB_READ_IS=absent pull p-absent ensure_node_pull_credentials
check "harbor.sh, no harbor-node-pull and no such robot: asks Harbor for one" called "api POST /robots"
for c in 'HTTP 500|[]\n500' 'no answer|\n000' 'no list|{"errors": []}\n200' 'half a list|[{"name": "robot\n200' 'a robot without a name|[{"id": 3}]\n200' 'nothing|\n200'; do
  tag="p-list-${c%%|*}" tag=${tag// /-}; fresh "$tag"; STUB_READ="secret harbor-node-pull" STUB_READ_IS=absent ROBOTS=${c#*|} pull "$tag" ensure_node_pull_credentials
  check "harbor.sh, the list of robots answers with ${c%%|*}: stops, says so, creates no robot" stopped "$tag" "Could not read Harbor's robot accounts" "api POST"
done
fresh p-robot; STUB_READ="secret harbor-node-pull" STUB_READ_IS=absent ROBOTS='[{"name": "robot$node-pull", "id": 3}]\n200' pull p-robot ensure_node_pull_credentials
check "harbor.sh, the robot is there without its credential: stops, creates no second one" stopped p-robot "Robot node-pull exists" "api POST"
fresh p-unsure; STUB_PULL=robot/pull-marker VALID=2 pull p-unsure ensure_node_pull_credentials
check "harbor.sh, Harbor does not say whether it accepts harbor-node-pull: stops, replaces nothing" stopped p-unsure "Nothing is replaced on that guess" "api "
fresh p-refused; STUB_PULL=robot/old VALID=1 pull p-refused ensure_node_pull_credentials
check "harbor.sh, Harbor refuses harbor-node-pull: asks for a new robot" called "api POST /robots"
fresh p-lacks; STUB_PULL=robot/pull-marker STUB_LACKS=harbor-node-pull/password pull p-lacks ensure_node_pull_credentials
check "harbor.sh, harbor-node-pull has no password: stops, names the key, asks Harbor for nothing" stopped p-lacks \
  "Secret harbor/harbor-node-pull is there, but has no usable value for: password" "api "
fresh p-there; STUB_PULL=robot/pull-marker pull p-there ensure_node_pull_credentials
check "harbor.sh, harbor-node-pull is there: kept, asks Harbor for no robot" bash -c '[[ "$1" == 0 ]] && ! grep -q "^api " "$2"' _ "$(rc p-there)" "$STUB_LOG"
fresh p-noargo; STUB_READ="ns argocd" STUB_READ_IS=absent pull p-noargo ensure_private_projects 0
check "harbor.sh, no Argo CD: goes on to the projects" called "api GET /projects/library"
fresh p-nocharts; STUB_READ="secret repo-harbor-charts" STUB_READ_IS=absent STUB_THERE=ns/argocd pull p-nocharts ensure_private_projects 0
check "harbor.sh, Argo CD without repo-harbor-charts: refused, says that it is missing" stopped p-nocharts "repo-harbor-charts is missing" "api "
fresh p-charts; STUB_THERE="ns/argocd secret/repo-harbor-charts" pull p-charts ensure_private_projects 0
check "harbor.sh, Argo CD with repo-harbor-charts: goes on to the projects" called "api GET /projects/library"

ALL="deploy/cert-manager clusterissuer/letsencrypt-prod deploy/dex"
identity() { # identity <tag>: identity.sh without Pomerium, on a GitHub connector with the org a
  oauth; yq -i '.connectors = [{"type": "github", "config": {"orgs": [{"name": "a"}]}}]' "$STUB_STATE/dex-config.yaml"; annotated; : >"$STUB_LOG"
  run "$1" identity --skip-pomerium
}
for how in timeout forbidden; do
  for c in "deploy cert-manager|Deployment cert-manager/cert-manager" "clusterissuer letsencrypt-prod|ClusterIssuer letsencrypt-prod" "deploy dex|Deployment sso/dex"; do
    tag="i-${c%%|*}-$how" tag=${tag// /-}; fresh "$tag"; STUB_THERE=$ALL STUB_READ=${c%%|*} STUB_READ_IS=$how identity "$tag"
    check "identity.sh, ${c#*|} cannot be read ($how): stops, names it, installs nothing" stopped "$tag" "${c#*|}" "helm upgrade"
    check "identity.sh, ${c#*|} cannot be read ($how): nothing applied" test ! -s "$STUB_LOG.applied"
  done
  fresh "i-helm-$how"; STUB_THERE=$ALL STUB_HELM_LIST=$how identity "i-helm-$how"
  check "identity.sh, helm list fails ($how): stops, says so, does not install Dex" stopped "i-helm-$how" "Could not read the Helm releases in sso" "helm upgrade"
done
fresh i-nocm; STUB_THERE=$ALL STUB_READ="deploy cert-manager" STUB_READ_IS=absent STUB_HELM_LIST=$(release dex sso) identity i-nocm
check "identity.sh, no cert-manager: installs it" called "upgrade --install cert-manager"
fresh i-noissuer; STUB_THERE=$ALL STUB_READ="clusterissuer letsencrypt-prod" STUB_READ_IS=absent STUB_HELM_LIST=$(release dex sso) identity i-noissuer
check "identity.sh, no ClusterIssuer: creates it" test "$(writes ClusterIssuer/letsencrypt-prod)" = 1
fresh i-there; STUB_THERE=$ALL STUB_HELM_LIST=$(release dex sso) identity i-there
check "identity.sh, all of it there: installs nothing, the OAuth Secret is not written" bash -c '[[ "$1" == 00 ]] && ! grep -q "upgrade --install" "$2"' _ \
  "$(rc i-there)$(writes Secret/github-oauth-credentials)" "$STUB_LOG"
fresh i-x; newtmp; X=1 STUB_THERE="${ALL% *}" STUB_READ="deploy dex -o name" STUB_READ_IS=absent TMPDIR=$T PATH="$WORK/argv:$PATH" identity i-x
check "identity.sh, no Dex, no release: applies the OAuth Secret and installs Dex with GitHub's client secret" test \
  "$(writes Secret/github-oauth-credentials) $(called "upgrade --install dex" && value .config.github.clientSecret)" = "1 github-marker"
check "identity.sh, bash -x: traced, without GitHub's client secret and the App's key" bash -c 'grep -q "^+ " "$1" && [[ "$2" == yes ]]' _ \
  "$WORK/i-x.out" "$(none "$WORK/i-x.out" github-marker not-a-key && echo yes)"
check "identity.sh, bash -x: neither in an argument" none "$STUB_LOG" github-marker not-a-key
CF='cf-marker $x "q" \b é'
fresh i-cf; newtmp; X=1 STUB_THERE=$ALL STUB_READ="deploy cert-manager" STUB_READ_IS=absent STUB_HELM_LIST=$(release dex sso) \
  TMPDIR=$T PATH="$WORK/argv:$PATH" identity i-cf
check "identity.sh, bash -x, no cert-manager: traced, without the Cloudflare token" bash -c 'grep -q "^+ " "$1" && ! grep -q cf-marker "$1"' _ "$WORK/i-cf.out"
check "identity.sh: the Cloudflare token is in no argument" bash -c '! grep -q cf-marker "$1"' _ "$STUB_LOG"
check "identity.sh: the Secret has the Cloudflare token to the byte" test \
  "$(yq -N 'select(.metadata.name == "cloudflare-api-token") | .metadata.namespace + " " + .data["api-token"]' "$STUB_LOG.applied")" = "cert-manager $(printf %s "$CF" | base64 | tr -d '\n')"
fresh i-cf-reject; STUB_APPLY_FAIL=cloudflare-api-token STUB_THERE=$ALL STUB_READ="deploy cert-manager" STUB_READ_IS=absent identity i-cf-reject
check "identity.sh, the Cloudflare Secret is rejected: stops, names it, without the token" bash -c \
  '[[ "$1" != 0 ]] && grep -q "Could not write Secret cert-manager/cloudflare-api-token" "$2" && ! grep -q "cf-marker\|All validations passed" "$2"' _ "$(rc i-cf-reject)" "$WORK/i-cf-reject.out"
unset CF
fresh i-restart; STUB_RESTART_FAIL=1 STUB_THERE=$ALL STUB_HELM_LIST=$(release dex sso) identity i-restart
check "identity.sh --skip-pomerium, Dex cannot be restarted after a change of the orgs: exits non-zero, not 'all validations passed'" bash -c \
  '[[ "$1" != 0 && "$2" -gt 0 ]] && ! grep -q "All validations passed" "$3"' _ "$(rc i-restart)" "$(writes ConfigMap/dex-config)" "$WORK/i-restart.out"
fresh i-reject; STUB_APPLY_FAIL=github-oauth-credentials STUB_THERE="${ALL% *}" STUB_READ="deploy dex -o name" STUB_READ_IS=absent identity i-reject
check "identity.sh, GitHub's OAuth Secret is rejected: stops, names it, without the client secret that kubectl quotes" bash -c \
  '[[ "$1" != 0 && "$3" == yes ]] && grep -q "Could not write .*github-oauth-credentials" "$2" && ! grep -q "All validations passed" "$2"' _ \
  "$(rc i-reject)" "$WORK/i-reject.out" "$(none "$WORK/i-reject.out" github-marker && echo yes)"
fresh i-reject-x; newtmp; X=1 STUB_APPLY_FAIL=github-oauth-credentials STUB_THERE="${ALL% *}" STUB_READ="deploy dex -o name" STUB_READ_IS=absent \
  TMPDIR=$T PATH="$WORK/argv:$PATH" identity i-reject-x
check "identity.sh, bash -x, GitHub's OAuth Secret is rejected: stops, names it, without the client secret in the trace" bash -c \
  '[[ "$1" != 0 && "$3" == yes ]] && grep -q "^+ " "$2" && grep -q "Could not write .*github-oauth-credentials" "$2"' _ \
  "$(rc i-reject-x)" "$WORK/i-reject-x.out" "$(none "$WORK/i-reject-x.out" github-marker not-a-key && none "$STUB_LOG" github-marker not-a-key && echo yes)"
fresh i-helmfail; STUB_HELM_FAIL=1 STUB_THERE="${ALL% *}" STUB_READ="deploy dex -o name" STUB_READ_IS=absent identity i-helmfail
check "identity.sh, Dex cannot be installed: stops with Helm's exit code, without the client secret that Helm quotes" bash -c \
  '[[ "$1" != 0 && "$3" == yes ]] && grep -q "Helm failed (exit 1)" "$2" && ! grep -q "All validations passed" "$2"' _ \
  "$(rc i-helmfail)" "$WORK/i-helmfail.out" "$(none "$WORK/i-helmfail.out" github-marker && echo yes)"
fresh i-rollout; STUB_ROLLOUT_FAIL=dex STUB_THERE=$ALL STUB_HELM_LIST=$(release dex sso) identity i-rollout
check "identity.sh, the rollout of Dex does not finish while the old pods answer: exits non-zero, not 'all validations passed'" bash -c \
  '[[ "$1" != 0 ]] && ! grep -q "All validations passed" "$2"' _ "$(rc i-rollout)" "$WORK/i-rollout.out"
orgs() { yq '[.connectors[].config.orgs[].name] | join(" ")' "$STUB_STATE/$1.yaml"; }
fresh i-orgs; STUB_THERE=$ALL STUB_HELM_LIST=$(release dex sso) identity i-orgs
check "identity.sh, a change of the orgs: Dex runs them, and the run says so" bash -c '[[ "$1" == "0 fake-org fake-org" ]] && grep -q "connector orgs now: fake-org" "$2"' _ \
  "$(rc i-orgs) $(orgs dex-config) $(orgs loaded)" "$WORK/i-orgs.out"
fresh i-back; STUB_LATE_RESTORE=once STUB_THERE=$ALL STUB_HELM_LIST=$(release dex sso) identity i-back
check "identity.sh, something puts the old orgs back during the restart: written again, and Dex runs the new ones" test \
  "$(rc i-back) $(orgs dex-config) $(orgs loaded)" = "0 fake-org fake-org"
for c in "STUB_LATE_RESTORE=always|are put back each time" "STUB_APPLY_LOST=ConfigMap|are not kept by the API server"; do
  tag="i-${c%%=*}"; fresh "$tag"; (export "${c%%|*}"; STUB_THERE=$ALL STUB_HELM_LIST=$(release dex sso) identity "$tag")
  check "identity.sh, the new orgs ${c#*|}: exits non-zero, and does not say that Dex has them" bash -c \
    '[[ "$1" != 0 && "$3" == a ]] && ! grep -qE "connector orgs now|All validations passed" "$2"' _ "$(rc "$tag")" "$WORK/$tag.out" "$(orgs dex-config)"
done

fresh github; openssl genrsa -out "$WORK/app.pem" 2048 2>/dev/null
K=$(cat "$WORK/app.pem") yq -i '.stringData.githubAppPrivateKey = strenv(K)' "$INFRA_ENVS_ROOT/shared/secrets.plain/github-app-credentials.yaml"
PATH="$WORK/argv:$PATH" bash -xeuo pipefail -c 'unset GITHUB_API_URL; ENV_NAME=fake; source "$1/tools/provision-common.sh"
  provision::github_validate_credentials; provision::github_get_installation_token >"$2"' _ "$REPO" "$WORK/github.token" >"$WORK/github.out" 2>&1 </dev/null && rc=0 || rc=$?
check "GitHub App: the credentials are accepted, and the installation token is returned" test "$rc $(cat "$WORK/github.token")" = "0 installation-marker"
check "GitHub App, bash -x: neither token in the output" bash -c '! grep -qE "eyJ|installation-marker" "$1"' _ "$WORK/github.out"
check "GitHub App: three requests, no JWT and no installation token in an argument" bash -c '[[ "$1" == 3 ]] && ! grep -qE "eyJ|installation-marker" "$2"' _ \
  "$(grep -c "^curl .*https://api.github.com/" "$STUB_LOG")" "$STUB_LOG"

echo
if (( fails )); then echo "$fails check(s) failed" >&2; exit 1; fi
echo "All checks passed"
