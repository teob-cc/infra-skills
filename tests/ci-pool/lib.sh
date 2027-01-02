# Shared by the parts of run.sh.
# shellcheck shell=bash
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck disable=SC2034  # used by the parts
REPO="$(cd "$HERE/../.." && pwd)"
WORK="$(mktemp -d -t ci-pool-test-XXXX)"
trap 'rm -rf "$WORK"' EXIT
# shellcheck source=tests/no-network.sh
source "$REPO/tests/no-network.sh"
cp -R "$HERE/envs" "$WORK/envs"
export KUBECONFIG=/dev/null PATH="$HERE/stubs:$PATH" INFRA_ENVS_ROOT="$WORK/envs"
export STUB_STATE="$WORK/state" STUB_LOG="$WORK/log"
failures=0
ok() { echo "ok    $*"; }
fail() { echo "FAIL  $*"; failures=$((failures + 1)); }
check() { # <description> <command...>
  local d="$1"; shift
  if "$@" >/dev/null 2>&1; then ok "$d"; else fail "$d"; fi
}
refuses() { # <description> <text it must say> <command...>
  local d="$1" text="$2" out; shift 2
  if out=$("$@" 2>&1); then fail "$d (it did not refuse)"; return; fi
  if grep -qF -- "$text" <<<"$out"; then ok "$d"; else fail "$d (it said: $(tail -1 <<<"$out"))"; fi
}
q() { jq -e "$1" "$2"; } # <jq test> <file>
finish() { ((failures == 0)) || { echo "$failures check(s) failed"; exit 1; }; }
