#!/usr/bin/env bash
# Checks tools/k3s/argocd.sh and the Dex client registration it uses, without a cluster: kubectl,
# helm and curl are stand-ins (stubs/), the environment is a fake (envs/).
#
#   1. provision::dex_register_client: the secret in Dex's config wins, is returned and copied to the
#      Kubernetes Secret, without a warning; a client without one gets the Secret's value and the
#      warning; a new client is added (yq is the real one);
#   2. argocd.sh runs end to end while the old pods are still around; a rollout that never finishes
#      fails the validation; a Dex that is not ready is only a warning;
#   3. the Helm values have no key the chart does not know; the repo server keeps its git settings;
#   4. lint: no script selects Dex pods by a label the Dex chart does not set; no yq call uses `empty`,
#      which only jq has;
#   5. identity.sh counts the ready cert-manager pods as one number, also when none is ready.
# Usage: tests/argocd/run.sh   (needs yq, jq; one check of 4 needs the real helm, skipped without it)
# shellcheck disable=SC2016
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
REPO="$(cd "$HERE/../.." && pwd)"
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
}
register() { # register <client> <uris>: the returned secret in $WORK/reg.out, messages in $WORK/reg.err
  bash -euo pipefail -c 'source "$1/tools/provision-common.sh"; provision::dex_register_client "$2" "$2" "$3"' \
    _ "$REPO" "$1" "$2" >"$WORK/reg.out" 2>"$WORK/reg.err" </dev/null
}
argocd() { # argocd <tag>: output in $WORK/<tag>.out, exit code in $WORK/<tag>.rc
  local rc=0; bash "$REPO/tools/k3s/argocd.sh" fake >"$WORK/$1.out" 2>&1 </dev/null || rc=$?; echo "$rc" >"$WORK/$1.rc"
}
out() { cat "$WORK/reg.out"; }
k8s() { cat "$STUB_STATE/secrets/dex-client-$1"; }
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

echo "== 2. argocd.sh against stubs"
fresh full; argocd full
check "runs while old pods are still listed" test "$(cat "$WORK/full.rc")" = 0
check "Dex is reported ready" grep -q "Dex is running and ready" "$WORK/full.out"
check "validation passed" grep -q "All validations passed" "$WORK/full.out"
fresh stuck; STUB_ROLLOUT_FAIL=argocd-server argocd stuck
check "a server rollout that never finishes: exits non-zero and says so" \
  bash -c '[[ "$1" != 0 ]] && grep -q "Argo CD server not ready" "$2"' _ "$(cat "$WORK/stuck.rc")" "$WORK/stuck.out"
fresh nodex; STUB_ROLLOUT_FAIL=dex argocd nodex
check "Dex not ready: a warning, the run goes on" \
  bash -c '[[ "$1" == 0 ]] && grep -q "Dex is deployed but not ready" "$2"' _ "$(cat "$WORK/nodex.rc")" "$WORK/nodex.out"

echo "== 3. Helm values"
V="$WORK/full/values.yaml"
check "top-level keys are the chart's" test "$(yq 'keys | sort | join(" ")' "$V")" = \
  "applicationSet commitServer configs controller dex global notifications redis repoServer server"
check "the repo server has its git settings" \
  test "$(yq '[.repoServer.env[].name] | join(" ")' "$V")" = "ARGOCD_GIT_USE_SSH_AGENT GIT_SSH_COMMAND"
check "the Dex client secret reaches the values" test "$(yq '.configs.secret.extra."oidc.default.clientSecret"' "$V")" = secret-in-dex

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
pods() { # pods <Ready statuses>: the count line validate_deployment prints for these cert-manager pods
  STATUSES=$1 bash -euo pipefail -c '
    info() { echo "$*"; }; warn() { echo "$*"; }; log() { :; }
    kubectl() { case "$*" in
      "get clusterissuer"*) echo True ;;
      *jsonpath*) printf %s "$STATUSES" ;;
      *--no-headers*) for s in $STATUSES; do echo "pod $s"; done ;; esac; }
    source "$1"
    NAMESPACE_CERT_MANAGER=cert-manager SKIP_CERT_MANAGER=false SKIP_DEX=true SKIP_POMERIUM=true
    validate_deployment' _ "$WORK/validate.sh" 2>&1 | grep -A1 "cert-manager pods ready"
}
check "none ready: one number, not two lines" grep -q "pods ready: 0/2$" <<<"$(pods "False False")"
check "no pods: 0/0 is not ready" grep -q "✗ cert-manager pods ready: 0/0$" <<<"$(pods "")"
check "all ready" grep -q "✓ cert-manager pods ready: 2/2$" <<<"$(pods "True True")"

echo
if (( fails )); then echo "$fails check(s) failed" >&2; exit 1; fi
echo "All checks passed"
