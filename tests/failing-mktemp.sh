#!/usr/bin/env bash
# Runs a test script with a mktemp that fails, and checks that the script stops and leaves the folder
# it runs in alone. bash 3.2 (macOS) accepts `cd ""`, so WORK="$(cd "$(mktemp -d)" && pwd -P)" names the
# current folder when mktemp fails, and the script's EXIT trap then deletes what is in it.
#
# Usage: tests/failing-mktemp.sh <test script> <scratch folder>
# The script runs in a new folder under the scratch folder, never in the folder of the caller.
set -euo pipefail

# A test calls this on itself; the copy that runs below must not do so again.
[ -z "${IN_FAILING_MKTEMP:-}" ] || exit 0
script="$(cd "$(dirname "$1")" && pwd)/$(basename "$1")"
[ -f "$script" ] && [ -n "$2" ] && [ -d "$2" ] || { echo "Usage: $0 <test script> <scratch folder>" >&2; exit 2; }
scratch="$2/failing-mktemp"
mkdir "$scratch" "$scratch/bin"

result=0
for how in "exit 1" "exit 0"; do # with an error, and without one but also without a name
  printf '#!/bin/sh\n%s\n' "$how" > "$scratch/bin/mktemp"; chmod +x "$scratch/bin/mktemp"
  mkdir -p "$scratch/cwd/folder"; echo kept > "$scratch/cwd/file"; echo kept > "$scratch/cwd/folder/file"
  before="$(cd "$scratch/cwd" && find . | sort)"
  # No workflows there: a script that goes on all the same ends soon.
  if (cd "$scratch/cwd" && IN_FAILING_MKTEMP=1 WORKFLOWS="$scratch/none" PATH="$scratch/bin:$PATH" "$BASH" "$script") \
    > "$scratch/log" 2>&1; then
    echo "      | mktemp ($how): $(basename "$script") did not stop"; result=1
  fi
  if [ "$(cd "$scratch/cwd" 2>/dev/null && find . | sort)" != "$before" ]; then
    echo "      | mktemp ($how): $(basename "$script") changed the folder it runs in"; result=1
  fi
  grep -q 'mktemp' "$scratch/log" || { echo "      | mktemp ($how): no message about mktemp"; result=1; }
done
exit "$result"
