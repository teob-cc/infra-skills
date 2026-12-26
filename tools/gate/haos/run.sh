#!/usr/bin/env bash
# Runs a gate (docs/GATE.md) in a container that shares the network of its host: the local app of
# Home Assistant OS next to this file. The gate is the one "gate.sh <env> render --out DIR
# --with-secret" wrote; four of those files are in /config: gate.conf, gate.nft, gate.env and
# gate-apply, the helper that the systemd unit calls on an ordinary host. This script does what
# that unit does, in the same order:
#
#   1. the firewall table (gate-apply rules), before the interface exists;
#   2. amneziawg-go;
#   3. the tunnel's settings, the address and the routes (gate-apply start).
#
# It refuses to start, and says why, when a file is missing, the settings hold no private key,
# there is no TUN device, the host does not pass packets on although the peers need it, or nft
# does not load the table. A tunnel never runs without its rules.
#
# Docker sets the policy of the host's FORWARD chain to drop, and a packet that one firewall
# drops is dropped whatever another one says. So the script lets packets that enter or leave the
# tunnel interface pass that chain, in every kind of iptables that holds Docker's chains. That
# lets nothing new through: the gate's own table still judges each of those packets.
#
# While it runs it looks at the files every few seconds. Changed files are applied with
# "gate-apply sync": peers that stay keep their sessions. At stop the tunnel goes down and the
# table and the FORWARD rules are removed.
#
# GATE_ETC_DIR: where the files are (/config). GATE_POLL_SECONDS: how often it looks (5).
set -euo pipefail

dir="${GATE_ETC_DIR:-/config}"; export GATE_ETC_DIR="$dir"
POLL="${GATE_POLL_SECONDS:-5}"
CHAIN="INFRA-GATE"
TUN_DEV=/dev/net/tun

say() { echo "[gate] $*"; }
refuse() { say "not started: $*"; exit 1; }

# What is wrong with the files, in one line; nothing when they can be used.
files_problem() {
  local f
  for f in gate.conf gate.nft gate.env gate-apply; do
    [ -s "$dir/$f" ] || { echo "$dir/$f is missing or empty. The app's configuration directory needs gate.conf, gate.nft, gate.env and gate-apply from 'gate.sh <env> render --out DIR --with-secret'"; return; }
  done
  grep -q '^PrivateKey = ' "$dir/gate.conf" || { echo "$dir/gate.conf holds no private key: it was rendered without --with-secret"; return; }
  [ -n "$(table_of)" ] || { echo "$dir/gate.nft names no table: not a file of gate.sh"; return; }
  [[ "$(value_of IFACE)" =~ ^[A-Za-z0-9_.-]{1,15}$ ]] || { echo "$dir/gate.env names no interface: not a file of gate.sh"; return; }
  case "$(value_of FORWARDING)" in yes | no) ;; *) echo "$dir/gate.env does not say whether the gate passes packets on (FORWARDING): render it again with this version of gate.sh"; return ;; esac
}
table_of() { sed -n 's/^table inet \([A-Za-z0-9_]\{1,\}\)$/\1/p' "$dir/gate.nft" | head -n 1; }
value_of() { # <name>: a value of gate.env as the helper reads it
  # shellcheck disable=SC1091
  (set +u; . "$dir/gate.env"; printf '%s' "${!1}")
}
helper() { bash "$dir/gate-apply" "$@"; }
stamp() { cat "$dir/gate.conf" "$dir/gate.nft" "$dir/gate.env" "$dir/gate-apply" 2>&1 | sha256sum | cut -c1-16; }
summary() { echo "$(grep -c '^\[Peer\]$' "$dir/gate.conf") peer(s) with a tunnel, rules digest $(sed -n 's/.*comment "digest \([0-9a-f]*\)".*/\1/p' "$dir/gate.nft" | head -n 1)"; }

# --- The other firewall of the host ---------------------------------------------------------------
# The kinds of iptables that hold forwarded packets back: Docker's chains are there, or the
# policy of FORWARD is drop. The older kind is asked only when the kernel already has its filter
# table for this network: asking would create that table, and every later call of the newer
# kind would warn about it.
legacy_unused() {
  local names=/proc/net/ip_tables_names tables
  [ -e "$names" ] || return 0
  tables="$(cat "$names" 2>/dev/null)" || return 1
  ! grep -qx filter <<<"$tables"
}
holding() {
  local b rules
  for b in iptables-nft iptables-legacy; do
    if [ "$b" = iptables-legacy ] && legacy_unused; then continue; fi
    rules="$("$b" -S 2>/dev/null)" || continue
    case "$rules" in *DOCKER* | *"-P FORWARD DROP"*) echo "$b" ;; esac
  done
}
opened=""
forward_open() {
  local b now=""
  for b in $(holding); do
    "$b" -N "$CHAIN" 2>/dev/null || true
    "$b" -C "$CHAIN" -i "$IFACE" -j ACCEPT 2>/dev/null || "$b" -A "$CHAIN" -i "$IFACE" -j ACCEPT
    "$b" -C "$CHAIN" -o "$IFACE" -j ACCEPT 2>/dev/null || "$b" -A "$CHAIN" -o "$IFACE" -j ACCEPT
    "$b" -C FORWARD -j "$CHAIN" 2>/dev/null || "$b" -I FORWARD 1 -j "$CHAIN"
    now="$now $b"
  done
  if [ "$now" != "$opened" ]; then
    if [ -n "$now" ]; then say "packets of $IFACE pass the host's FORWARD chain (${now# }, chain $CHAIN); the gate's table judges them"
    else say "no other firewall holds forwarded packets back: nothing added to iptables"; fi
  fi
  opened="$now"
}
forward_close() {
  local b
  for b in $opened; do
    while "$b" -D FORWARD -j "$CHAIN" 2>/dev/null; do :; done
    "$b" -F "$CHAIN" 2>/dev/null || true
    "$b" -X "$CHAIN" 2>/dev/null || true
  done
  opened=""
}
forward_rules() { if [ "$FORWARDING" = yes ]; then forward_open; else forward_close; fi; }
passes_on() { [ "$(cat /proc/sys/net/ipv4/ip_forward 2>/dev/null)" = 1 ]; }

# --- Start ----------------------------------------------------------------------------------------
problem="$(files_problem)"; [ -z "$problem" ] || refuse "$problem"
IFACE="$(value_of IFACE)"; FORWARDING="$(value_of FORWARDING)"; TABLE="$(table_of)"
[ -c "$TUN_DEV" ] || refuse "no TUN device ($TUN_DEV): the app needs it in its list of devices"
if [ "$FORWARDING" = yes ] && ! passes_on; then
  refuse "the host does not pass packets on (net.ipv4.ip_forward is not 1) and the peers of this gate need it"
fi
if ! problem="$(helper rules 2>&1)"; then
  if ! nft list tables >/dev/null 2>&1; then
    refuse "nft cannot use the kernel's nf_tables here ($(nft list tables 2>&1 | head -n 1)). The gate's rules are an nft table: without it no tunnel is started"
  fi
  refuse "nft did not load $dir/gate.nft: $problem"
fi
nft list table inet "$TABLE" >/dev/null 2>&1 || refuse "the table inet $TABLE is not there after loading $dir/gate.nft"

tunnel=""
stop() {
  if [ -n "$tunnel" ]; then kill "$tunnel" 2>/dev/null || true; wait "$tunnel" 2>/dev/null || true; fi
  ip link del "$IFACE" 2>/dev/null || true
  nft delete table inet "$TABLE" 2>/dev/null || true
  forward_close
}
trap 'stop; say "stopped: no tunnel, no table, no rule left in FORWARD"; exit 0' TERM INT

forward_rules
# A socket left by a run that was killed keeps amneziawg-go from starting.
rm -f "/var/run/amneziawg/$IFACE.sock"
LOG_LEVEL="${LOG_LEVEL:-error}" amneziawg-go -f "$IFACE" &
tunnel=$!
if ! helper start; then say "the tunnel did not come up"; stop; exit 1; fi
seen="$(stamp)"; waiting=""
say "up: $IFACE, $(value_of PORT)/udp, $(summary)"

# --- Changed files --------------------------------------------------------------------------------
apply_change() {
  local problem out
  problem="$(files_problem)"
  [ -z "$problem" ] || { say "the changed files are not applied: $problem"; return; }
  [ "$(value_of IFACE)" = "$IFACE" ] && [ "$(table_of)" = "$TABLE" ] || { say "the changed files are not applied: another interface or table needs a restart of the app"; return; }
  if out="$(helper sync 2>&1)"; then
    FORWARDING="$(value_of FORWARDING)"
    forward_rules
    [ "$FORWARDING" != yes ] || passes_on || say "the host does not pass packets on (net.ipv4.ip_forward is not 1) and the peers of this gate now need it"
    say "applied: $(summary)"
  else
    say "the changed files are not applied in full: $out"
  fi
}
while kill -0 "$tunnel" 2>/dev/null; do
  sleep "$POLL" &
  wait $! || true
  kill -0 "$tunnel" 2>/dev/null || break
  if ! nft list table inet "$TABLE" >/dev/null 2>&1; then
    say "the table inet $TABLE is gone: loading it again"
    helper rules || { say "the table does not load: stopping the tunnel"; stop; exit 1; }
  fi
  forward_rules
  now="$(stamp)"
  [ "$now" != "$seen" ] || { waiting=""; continue; }
  # Files that are being copied: wait until they are the same twice in a row.
  if [ "$now" != "$waiting" ]; then waiting="$now"; continue; fi
  apply_change
  seen="$now"; waiting=""
done
say "amneziawg-go stopped"
stop
exit 1
