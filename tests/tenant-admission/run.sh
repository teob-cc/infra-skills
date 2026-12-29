#!/usr/bin/env bash
# Checks the preflight of `tools/k3s/tenant-admission.sh <env> --plan` (INFRA-247) without a
# cluster: kubectl is a stand-in (stubs/kubectl) that answers from a fixture directory (fixtures/)
# and fails on any verb that changes something and on any call it does not know; the environment
# is a fake (envs/fake: tenant "symbioen", shared namespace "shared-agents"). Each plan's preflight
# lines must equal expected/<fixture>.txt, no line more and no line less:
#   1. unlabelled: symbioen-1 has neither the tenant label nor the tenant taint: both reported;
#   2. joined: a correct symbioen-1 gives no line, and worker-9 with the tenant label is wrongly
#      named. No line either for: the node-exporter pod (TENANT_NODE_DAEMONSETS) that the scheduler
#      put on symbioen-1, the tenant's own pins, and pods and templates that name a node of no
#      tenant (fake-1; symbioenx-1, which only looks like one) or no node;
#   3. pins: outside the tenant namespaces, a bare pod and a template of each kind (Deployment,
#      StatefulSet, DaemonSet, Job, CronJob) with nodeName symbioen-1 are reported, though only the
#      Deployment has a pod. So are a pin to a tenant node that does not exist yet, and pins in a
#      shared namespace and in the template of an allowed node agent (the policy exempts these
#      from the toleration rule only). A bare pod that also tolerates the tenant taint gets both
#      lines. Pods with an owner give no line of their own: one of the Deployment, one of a custom
#      controller, a mirror pod;
#   4. a refused read of the nodes, pods, namespaces or controllers stops the run: it is not taken
#      for an empty list;
#   5. --print equals golden/print.json, recorded from origin/main 7b548f9, byte for byte, and
#      calls no kubectl;
#   6. no run calls a verb that changes the cluster, or anything else the stub does not know.
#
# Usage: tests/tenant-admission/run.sh   (needs bash and jq). TA_SCRIPT=<path> runs another
#        tenant-admission.sh (for example origin/main's, in a checkout of that commit) against the
#        same checks.
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
REPO="$(cd "$HERE/../.." && pwd)"
SCRIPT="${TA_SCRIPT:-$REPO/tools/k3s/tenant-admission.sh}"
command -v jq >/dev/null 2>&1 || { echo "Missing: jq" >&2; exit 1; }
WORK="$(mktemp -d -t tenant-admission-test-XXXX)"
export KUBECONFIG=/dev/null PATH="$HERE/stubs:$PATH" INFRA_ENVS_ROOT="$HERE/envs"
unset TENANTS NODE_REGISTRATION_ALLOWLIST TENANT_NODE_SHARED_NAMESPACES TENANT_NODE_DAEMONSETS K3S_SHARED_AGENT_USERS

failures=0
ok() { echo "ok    $*"; }
fail() { echo "FAIL  $*"; failures=$((failures + 1)); }

only_reads() { # only_reads <name>: the stub refused no call of this run
  if [[ -e "$WORK/$1.log.refused" ]]; then
    fail "$1: only the known reads"; cat "$WORK/$1.log.refused"
  else
    ok "$1: only the known reads"
  fi
}
run() { # run <name> <fixture> <option> -> $WORK/<name>.{out,err,log}
  local rc=0
  : >"$WORK/$1.log"
  STUB_DIR="$HERE/fixtures/$2" STUB_LOG="$WORK/$1.log" bash "$SCRIPT" fake "$3" >"$WORK/$1.out" 2>"$WORK/$1.err" || rc=$?
  if (( rc == 0 )); then ok "$1: the run succeeds"; else fail "$1: the run ends with rc $rc"; cat "$WORK/$1.err"; fi
}
plan() { # plan <fixture> <what it shows>
  run "$1" "$1" --plan
  grep -F ' preflight: ' "$WORK/$1.err" | LC_ALL=C sort >"$WORK/$1.txt" || true
  if diff -u "$HERE/expected/$1.txt" "$WORK/$1.txt"; then ok "$1: $2"; else fail "$1: $2"; fi
  only_reads "$1"
}
stops() { # stops <name> <text of the call to refuse>
  local rc=0
  : >"$WORK/$1.log"
  STUB_FAIL="$2" STUB_DIR="$HERE/fixtures/pins" STUB_LOG="$WORK/$1.log" bash "$SCRIPT" fake --plan >"$WORK/$1.out" 2>"$WORK/$1.err" || rc=$?
  if (( rc != 0 )) && grep -qF "stub refuses: get " "$WORK/$1.err"; then ok "$1: a refused read stops the run"; else fail "$1: a refused read stops the run (rc $rc)"; fi
  only_reads "$1"
}

plan unlabelled "a tenant node without label and taint: both reported"
plan joined "a correct tenant node, a node agent on it and pins to other nodes give no line; a wrongly named node does"
plan pins "pods and pod templates outside the tenant namespaces that name a tenant node are reported"

stops no-nodes "get nodes"
stops no-pods "get pods"
stops no-namespaces "get ns"
for kind in deployments statefulsets daemonsets jobs cronjobs; do stops "no-$kind" "$kind"; done

run print joined --print
if cmp "$HERE/golden/print.json" "$WORK/print.out"; then ok "print: equals golden/print.json (origin/main 7b548f9)"; else fail "print: equals golden/print.json (origin/main 7b548f9)"; fi
if [[ ! -s "$WORK/print.log" ]]; then ok "print: no kubectl call"; else fail "print: no kubectl call"; cat "$WORK/print.log"; fi

echo
if (( failures > 0 )); then
  echo "$failures check(s) failed (work dir: $WORK)"
  exit 1
fi
echo "all checks passed"
rm -rf "$WORK"
