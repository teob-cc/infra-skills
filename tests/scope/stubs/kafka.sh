#!/usr/bin/env bash
# Stand-in for tools/k3s/kafka.sh (agent A's scope mode) in tests/scope/run.sh: logs its argv and the
# scope-mode variables to STUB_LOG.
set -uo pipefail
env_line=""
for v in NAMESPACE_KAFKA KAFKA_SCOPE KAFKA_REPLICAS KAFKA_RF KAFKA_MIN_ISR KAFKA_STORAGE_CLASS \
         STRIMZI_OPERATOR_NAMESPACE STRIMZI_WATCH_NAMESPACES KAFKA_MEMORY; do
  env_line+=" $v=${!v-<unset>}"
done
echo "kafka.sh $* |${env_line}" >>"${STUB_LOG:?}"
[[ " $* " == *" --watch health "* ]] && echo "Ready=True"
exit 0
