#!/usr/bin/env bash
# Checks the CI pool (docs/CI-POOL.md) without a cluster, a server or GitHub: kubectl, helm and the rest are
# stand-ins in stubs/, host/ (the k3s server) and up/. Runs scale-sets.sh (tools/k3s/runner-scale-sets.sh), autoscaler.sh
# (tools/k3s/ci-autoscaler.sh), keeper.sh (tools/k3s/ci-pool/keeper.sh) and backends.sh (tools/k3s/ci-backends.sh).
#
# Usage: tests/ci-pool/run.sh   (needs bash, jq, openssl)
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
status=0
for part in "$HERE"/[a-z]*.sh; do
  [[ "$(basename "$part")" != run.sh && "$(basename "$part")" != lib.sh ]] || continue
  echo "== $(basename "$part" .sh)"
  bash "$part" || status=1
done
if command -v promtool >/dev/null; then echo "== alerts"; promtool test rules "$HERE/alerts-test.yml" || status=1; else echo "== alerts: skipped, no promtool"; fi
exit "$status"
