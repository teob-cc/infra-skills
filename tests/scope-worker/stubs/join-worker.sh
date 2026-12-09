#!/usr/bin/env bash
# Stand-in for tools/k3s/join-worker.sh in tests/scope-worker/run.sh (copied over the real one in the
# test's copy of tools/). Logs its arguments and what it reads from the worker's env.properties to
# $STUB_LOG.join, and adds the node to (or, with --remove/--uninstall, removes it from) the fake cluster.
set -uo pipefail
env_name="$1" worker="$2"; shift 2
file="${INFRA_ENVS_ROOT:?}/${env_name}/${worker}/env.properties"
# shellcheck disable=SC1090
vals="$( (unset TENANT NODE_LABELS NODE_TAINTS REGISTRY_HOSTS; source "$file"
  echo "NODE_LABELS=${NODE_LABELS:-} NODE_TAINTS=${NODE_TAINTS:-} REGISTRY_HOSTS=${REGISTRY_HOSTS:-} TENANT=${TENANT:-} VLAN_IP=${VLAN_IP:-} SSH_VIA=${SSH_VIA:-}") )"
echo "join-worker.sh ${env_name} ${worker} $* | KUBECONFIG=${KUBECONFIG:-} | ${vals}" >> "${STUB_LOG:?}.join"
nodes="${STUB_STATE:?}/nodes"; touch "$nodes"
if [[ " $* " == *" --remove "* || " $* " == *" --uninstall "* ]]; then
  grep -vxF "$worker" "$nodes" > "$nodes.tmp"; mv "$nodes.tmp" "$nodes"
else
  grep -qxF "$worker" "$nodes" || echo "$worker" >> "$nodes"
fi
exit 0
