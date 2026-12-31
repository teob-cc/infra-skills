#!/usr/bin/env bash
# Checks the k3s volume sweep and the free-space check that tools/backup.sh installs on a host. Nothing leaves the machine:
# ssh, k3s and rdiff-backup are stand-ins (stubs/), the environment is a fake (envs/).
#
# What it checks:
#   1. backup.sh renders a sweep with no placeholder left that parses;
#   2. the sweep reads /data/k3s-storage when it exists, else k3s's default dir, and leaves out the
#      CloudNativePG volumes and every configured glob under the dir it reads;
#   3. no volume dir, a failed volume lookup or a failed rdiff: non-zero exit and no stamp;
#   4. backup.sh gives a repo without a stamp a first one, so NasBackupStale can fire for it.
#   5. the free-space check turns df output into metrics, and keeps the last values when it fails.
#
# Usage: tests/backup-sweep/run.sh
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
REPO="$(cd "$HERE/../.." && pwd)"
# In two steps: bash 3.2 takes `cd ""` for the current folder, and the trap would delete what is in it.
WORK="$(mktemp -d -t backup-sweep-test-XXXX)" && [ -n "$WORK" ] && [ -d "$WORK" ] \
  || { echo "mktemp made no scratch folder" >&2; exit 1; }
WORK="$(cd "$WORK" && pwd -P)"
trap 'rm -rf "$WORK"' EXIT
mkdir -p "$WORK/home" "$WORK/envs"
cp -R "$HERE/envs/fake" "$WORK/envs/"
mkdir "$WORK/envs/fake/secrets.plain"
echo "not a key" > "$WORK/envs/fake/secrets.plain/backup-ssh-id_ed25519"
export HOME="$WORK/home" INFRA_ENVS_ROOT="$WORK/envs" KUBECONFIG=/dev/null PATH="$HERE/stubs:$PATH"
export STUB_LOG="$WORK/ssh.log" STUB_SWEEP="$WORK/sweep" STUB_RDIFF="$WORK/rdiff.args" STUB_SPACE="$WORK/space"
unset BACKUP_K3S_EXCLUDES STUB_RC STUB_K3S_FAIL STUB_DF STUB_DF_RC

failures=0
check() { # <description> <command...>
  local d="$1"; shift
  if "$@"; then echo "ok    $d"; else echo "FAIL  $d"; failures=$((failures + 1)); fi
}
not() { ! "$@"; }

echo "== 0. a mktemp that fails"
check "the test stops and deletes nothing" "$BASH" "$REPO/tests/failing-mktemp.sh" "$0" "$WORK"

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

echo "== 5. free space on the backup host"
check "no placeholder left" not grep -q '@[A-Z]*@' "$WORK/space"
check "cron runs it every hour" grep -q '^50 \* \* \* \* /usr/local/bin/nas-backup-space$' "$STUB_LOG"
prom="$WORK/nas_backup_target_space.prom"
sed "s#/var/lib/node_exporter/textfile#$WORK#g" "$WORK/space" > "$WORK/space.local"
space() { rc=0; sh "$WORK/space.local" > "$WORK/run.out" 2>&1 || rc=$?; }
header="Filesystem 1024-blocks Used Available Capacity Mounted on"
good="$header
/dev/vg/lv 4000000000 3000000000 1000000000 75% /backups"
STUB_DF="$good" space
check "good answer: exit 0" eval '[[ $rc -eq 0 ]]'
check "  size and free space, in bytes" diff <(head -2 "$prom") \
  <(printf '%s\n' "nas_backup_target_size_bytes 4096000000000" "nas_backup_target_avail_bytes 1024000000000")
check "  the time of the check" grep -Eqx 'nas_backup_target_checked_timestamp_seconds [0-9]{10}' "$prom"
check "  asks with its own key, for the configured dir" \
  grep -q -- "-i /[^ ]*/id_ed25519_space .* backup@192.0.2.20 df -Pk '/backups/fake'\$" "$STUB_LOG"
if command -v promtool >/dev/null 2>&1; then
  check "  Prometheus can parse it" eval 'promtool check metrics --lint=none --extended < "$prom"'
fi
cp "$prom" "$WORK/before"
unchanged() { [[ $rc -ne 0 && ! -e "$prom.tmp" ]] && cmp -s "$prom" "$WORK/before"; }
STUB_DF_RC=255 space
check "ssh failed: non-zero, last values kept" unchanged
STUB_DF="$header" space
check "no figures in the answer: the same" unchanged
STUB_DF="" space
check "empty answer: the same" unchanged

if command -v shellcheck >/dev/null 2>&1; then
  echo "== 6. shellcheck"
  check "sweep, free-space check, stubs, this file" shellcheck -S warning "$WORK/sweep" "$WORK/space" "$HERE"/stubs/* "$HERE/run.sh"
fi
echo; if [[ $failures -eq 0 ]]; then echo "All checks passed."; else echo "$failures check(s) failed."; exit 1; fi
