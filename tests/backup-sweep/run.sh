#!/usr/bin/env bash
# Checks the k3s volume sweep that tools/backup.sh installs on a host. Nothing leaves the machine:
# ssh, k3s and rdiff-backup are stand-ins (stubs/), the environment is a fake (envs/).
#
# What it checks:
#   1. backup.sh renders a sweep with no placeholder left that parses;
#   2. the sweep reads /data/k3s-storage when it exists, else k3s's default dir, and leaves out the
#      CloudNativePG volumes and every configured glob under the dir it reads;
#   3. no volume dir, a failed volume lookup or a failed rdiff: non-zero exit and no stamp;
#   4. backup.sh gives a repo without a stamp a first one, so NasBackupStale can fire for it.
#
# Usage: tests/backup-sweep/run.sh
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
REPO="$(cd "$HERE/../.." && pwd)"
WORK="$(cd "$(mktemp -d -t backup-sweep-test-XXXX)" && pwd -P)"
trap 'rm -rf "$WORK"' EXIT
mkdir -p "$WORK/home" "$WORK/envs"
cp -R "$HERE/envs/fake" "$WORK/envs/"
mkdir "$WORK/envs/fake/secrets.plain"
echo "not a key" > "$WORK/envs/fake/secrets.plain/backup-ssh-id_ed25519"
export HOME="$WORK/home" INFRA_ENVS_ROOT="$WORK/envs" KUBECONFIG=/dev/null PATH="$HERE/stubs:$PATH"
export STUB_LOG="$WORK/ssh.log" STUB_SWEEP="$WORK/sweep" STUB_RDIFF="$WORK/rdiff.args"
unset BACKUP_K3S_EXCLUDES STUB_RC STUB_K3S_FAIL

failures=0
check() { # <description> <command...>
  local d="$1"; shift
  if "$@"; then echo "ok    $d"; else echo "FAIL  $d"; failures=$((failures + 1)); fi
}
not() { ! "$@"; }

echo "== 1. backup.sh renders the sweep"
"$REPO/tools/backup.sh" fake > "$WORK/out" 2>&1 || { cat "$WORK/out"; exit 1; }
check "no placeholder left" not grep -q '@[A-Z]*@' "$WORK/sweep"
check "it parses" sh -n "$WORK/sweep"

# The rendered sweep, with its absolute paths moved under a scratch root.
sed -e "s#/data/k3s-storage#$WORK/root/data/k3s-storage#g" \
  -e "s#/var/lib/rancher/k3s/storage#$WORK/root/var/lib/rancher/k3s/storage#g" \
  -e "s#/usr/local/bin/nas-backup-stamp .*#touch $WORK/stamped#" "$WORK/sweep" > "$WORK/sweep.local"
# The checks below read rc inside eval strings.
# shellcheck disable=SC2034
run() { rm -f "$WORK/stamped" "$STUB_RDIFF"; rc=0; sh "$WORK/sweep.local" > "$WORK/run.out" 2>&1 || rc=$?; }
stamped() { [[ -e "$WORK/stamped" ]]; }
excludes_under() { # <dir>: exactly the expected --exclude list
  diff <(grep -A1 -x -- --exclude "$STUB_RDIFF" | grep -v '^--') <(printf "$1/%s\n" 'pvc-1_db_main-1' \
    '*_observability_storage-loki-*' '*_harbor_data-harbor-trivy-*' '*_harbor_harbor-registry*' \
    '*_mysql_datadir-*' '*_minio_data/one-dir')
}

echo "== 2. where it reads"
default="$WORK/root/var/lib/rancher/k3s/storage"; redirect="$WORK/root/data/k3s-storage"
mkdir -p "$default"
run
check "only k3s's default dir: that one is backed up" grep -qx "$default" "$STUB_RDIFF"
check "  excludes under it" excludes_under "$default"
check "  stamped" stamped
rmdir "$default"; mkdir -p "$redirect"; ln -s "$redirect" "$default"
run
check "redirected to /data: /data/k3s-storage is backed up" grep -qx "$redirect" "$STUB_RDIFF"
check "  excludes under it" excludes_under "$redirect"
check "  stamped" stamped

echo "== 3. failures"
STUB_RC=2 run
check "rdiff warnings only (exit 2): success, stamped" eval '[[ $rc -eq 0 ]] && stamped'
STUB_RC=1 run
check "rdiff failed: exit 1, no stamp" eval '[[ $rc -eq 1 ]] && ! stamped'
STUB_K3S_FAIL=1 run
check "volume lookup failed: non-zero, rdiff not run, no stamp" eval '[[ $rc -ne 0 && ! -e $STUB_RDIFF ]] && ! stamped'
rm "$default"; rmdir "$redirect"
run
check "no volume dir: non-zero, rdiff not run, no stamp" eval '[[ $rc -ne 0 && ! -e $STUB_RDIFF ]] && ! stamped'
check "  and it says where it looked" grep -q "no k3s volume dir" "$WORK/run.out"

echo "== 4. first stamp"
for repo in fake fake-k3s-storage fake-k3s-server-state; do
  check "$repo: stamped only when it has none" \
    grep -q "test -e [^ ]*/nas_backup_${repo}.prom || /usr/local/bin/nas-backup-stamp ${repo}\$" "$STUB_LOG"
done

if command -v shellcheck >/dev/null 2>&1; then
  echo "== 5. shellcheck"
  check "sweep, stubs, this file" shellcheck -S warning "$WORK/sweep" "$HERE"/stubs/* "$HERE/run.sh"
fi
echo; if [[ $failures -eq 0 ]]; then echo "All checks passed."; else echo "$failures check(s) failed."; exit 1; fi
