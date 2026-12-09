#!/usr/bin/env bash
# Stand-in for tools/k3s/scylla.sh (agent A's scope mode) in tests/scope/run.sh: logs its argv and the
# scope-mode variables to STUB_LOG.
set -uo pipefail
env_line=""
for v in NAMESPACE_SCYLLA SCYLLA_SCOPE SCYLLA_MEMBERS SCYLLA_RF SCYLLA_STORAGE_CLASS; do
  env_line+=" $v=${!v-<unset>}"
done
echo "scylla.sh $* |${env_line}" >>"${STUB_LOG:?}"
exit 0
