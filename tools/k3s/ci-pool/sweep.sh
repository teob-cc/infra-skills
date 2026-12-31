#!/usr/bin/env bash
set -uo pipefail

# Runs beside each shared CI backend (tools/k3s/ci-backends.sh) in a container of the same image, so it has the
# backend's own client and reaches it on the pod's own address. It deletes what killed CI jobs left behind: names that
# match SWEEP_PATTERN and whose time stamp is older than SWEEP_AGE seconds. Everything else stays.
#
#   sweep.sh kafka|scylla|postgres
#
#   SWEEP_PATTERN   anchored regular expression whose first group is the time of creation, 10 digits of Unix seconds
#   SWEEP_AGE       seconds; longer than the longest job
#   SWEEP_EVERY     seconds between two runs; 0: run once and say by the exit code whether it worked

PATH="$PATH:/opt/kafka/bin"
backend="${1:-}"
: "${SWEEP_PATTERN:?}" "${SWEEP_AGE:?}" "${SWEEP_EVERY:?}"
broker=127.0.0.1:19092

list() {
  case "$backend" in
    kafka) kafka-topics.sh --bootstrap-server "$broker" --list ;;
    scylla) cqlsh "$(hostname -i)" -e 'SELECT JSON keyspace_name FROM system_schema.keyspaces' | sed -n 's/.*"keyspace_name": "\([^"]*\)".*/\1/p' ;;
    postgres) psql -h 127.0.0.1 -U postgres -d postgres -Atqc 'SELECT datname FROM pg_database' ;;
  esac
}

delete() { # <names, at most 40>
  local name all=""
  case "$backend" in
    kafka)
      for name in "$@"; do all+="${all:+|}${name//./\\.}"; done
      kafka-topics.sh --bootstrap-server "$broker" --delete --if-exists --topic "^($all)\$" ;;
    scylla)
      # No space after the last one: cqlsh takes it for an empty statement and fails.
      for name in "$@"; do all+="${all:+ }DROP KEYSPACE IF EXISTS \"$name\";"; done
      cqlsh --request-timeout=120 "$(hostname -i)" -e "$all" ;;
    postgres)
      # One by one: DROP DATABASE does not run inside a transaction, and several statements in one -c are one.
      for name in "$@"; do
        psql -h 127.0.0.1 -U postgres -d postgres -v ON_ERROR_STOP=1 -qc "DROP DATABASE IF EXISTS \"$name\" WITH (FORCE)" || return 1
      done ;;
  esac
}

sweep() {
  local names name now stale=() i status=0
  names=$(list) || { echo "sweep $backend: cannot list"; return 1; }
  now=$(date +%s)
  while IFS= read -r name; do
    # The second test keeps a careless pattern from putting quotes or worse into a statement.
    [[ "$name" =~ $SWEEP_PATTERN && -n "${BASH_REMATCH[1]:-}" ]] || continue
    local stamp="${BASH_REMATCH[1]}"
    [[ "$stamp" =~ ^[0-9]{10}$ && "$name" =~ ^[A-Za-z0-9._-]+$ ]] || continue
    ((now - 10#$stamp > SWEEP_AGE)) && stale+=("$name")
  done <<<"$names"
  for ((i = 0; i < ${#stale[@]}; i += 40)); do
    delete "${stale[@]:i:40}" </dev/null || status=1
  done
  echo "sweep $backend: $(grep -c . <<<"$names") names, ${#stale[@]} older than ${SWEEP_AGE}s$( ((status == 0)) && echo ', deleted' || echo ', NOT ALL DELETED')"
  return "$status"
}

case "$backend" in kafka | scylla | postgres) ;; *) echo "usage: $0 kafka|scylla|postgres" >&2; exit 2 ;; esac
if ((SWEEP_EVERY == 0)); then sweep; exit; fi
while :; do
  sleep "$SWEEP_EVERY"
  sweep
done
