#!/usr/bin/env bash
# Checks tools/gate/peer.sh (docs/GATE.md) without a machine: ssh, rsync and sops are the stand-ins
# of tests/gate/run.sh (stubs/), the machine's tools are stand-ins too (peer-hoststubs/ for awg,
# sudo, install and the tun module's tools, peer-fwstubs/ for iptables, hoststubs/ for the rest),
# and the environments are the fakes of envs/, copied to a temporary directory for every run.
# Nothing leaves this machine and no real key is read or made.
#
# What it checks:
#   1. calls that are refused before any machine is contacted;
#   2. host-setup: what goes over ssh, the binaries checked on this side first, and the add-peer
#      call it prints for an environment that lacks the peer or has it with another key; a login
#      that is not root gets no shell from sudo; --ssh-port reaches every ssh call;
#   3. up refuses unless every environment has the peer with the machine's key and one address;
#   4. up: what goes to the machine: the settings of one gate and of several, with a placeholder
#      where the private key goes, and no key of a gate; the unit's directives; --allow-in;
#   5. the machine scripts, run here against the stand-ins: host-setup makes the key once, a first
#      "up", a second one that changes nothing, a gate added and one taken away, another
#      interface name, the unit's helper, status, down with and without --forget-key; the same
#      through sudo for a login that is not root; the tun device that is missing; the filter of
#      --allow-in from its first rule to its last; and the private key is never anywhere but on
#      the machine;
#   6. shellcheck of the script, the new stand-ins and the two test files (when installed).
#
# Usage: tests/gate/peer-run.sh        (needs bash, base64, and sha256sum or shasum)
# Literal ${...} in single quotes below are code for another shell, not expansions.
# shellcheck disable=SC2016
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
REPO="$(cd "$HERE/../.." && pwd)"
TOOL="$REPO/tools/gate/peer.sh"
GATE="$REPO/tools/gate/gate.sh"
WORK="$(mktemp -d -t gate-peer-test-XXXX)"
trap 'rm -rf "$WORK"' EXIT
mkdir -p "$WORK/home/.ssh" "$WORK/bin"
# The tool looks for a key pair; the stand-in ssh never reads it.
: > "$WORK/home/.ssh/id_ed25519"; : > "$WORK/home/.ssh/id_ed25519.pub"
# The tool and the machine scripts call sha256sum; macOS has shasum.
if ! command -v sha256sum >/dev/null 2>&1; then
  printf '#!/usr/bin/env bash\nexec shasum -a 256 "$@"\n' > "$WORK/bin/sha256sum"; chmod +x "$WORK/bin/sha256sum"
fi
export HOME="$WORK/home" INFRA_ENVS_ROOT="$WORK/envs" PATH="$HERE/stubs:$WORK/bin:$PATH" STUB_LOG="$WORK/log"
unset STUB_SSH_OUT AGE_RECIPIENTS GATE_PORT GATE_SUBNET

failures=0
ok() { echo "ok    $*"; }
fail() { echo "FAIL  $*"; failures=$((failures + 1)); }
check() { # <description> <command...>
  local d="$1"; shift
  if "$@"; then ok "$d"; else fail "$d"; fi
}
contains() { [[ "$1" == *"$2"* ]]; }
lacks() { [[ "$1" != *"$2"* ]]; }
reset_log() { rm -f "$STUB_LOG".*; : > "$STUB_LOG.ssh"; : > "$STUB_LOG.rsync"; : > "$STUB_LOG.sops"; : > "$STUB_LOG.host"; }
ssh_calls() { wc -l < "$STUB_LOG.ssh" | tr -d ' '; }
sops_calls() { wc -l < "$STUB_LOG.sops" | tr -d ' '; }
M=192.0.2.50 # the machine
peer() { "$TOOL" "$@" --ssh-host "$M" 2>&1; }
gate() { "$GATE" "$@" 2>&1; }
pk() { printf '%s%s=' "$1" "$(printf 'A%.0s' $(seq 1 $((43 - ${#1}))))"; } # a made-up key
PRIVATE="$(pk PRIVATE)"; OTHER_PRIVATE="$(pk OTHERPRIVATE)"     # the keys of the two gates
MPRIV="$(pk machinePRIVATE)"                                    # the key of the machine ...
MPUB="$(tr 'A-Za-z' 'N-ZA-Mn-za-m' <<<"$MPRIV")"                # ... and what the stand-in awg makes of it
PLACEHOLDER="PrivateKey = <the private key of this device>"
# A fresh copy of the fake environments. Both have a gate here: its "encrypted" settings (the
# stand-in sops prints a file without its marker line as it is) and its public key. The gate of
# other has the obfuscation settings of fake's, as "init --params-from fake" gives them.
fresh_envs() {
  local e
  rm -rf "$WORK/envs"; cp -R "$HERE/envs" "$WORK/envs"
  mkdir -p "$WORK/envs/fake/secrets.sops" "$WORK/envs/other/secrets.sops" "$WORK/envs/other/gate"
  for e in "fake $PRIVATE" "other $OTHER_PRIVATE"; do
    printf '[Interface]\nPrivateKey = %s\nJc = 5\nJmin = 50\nJmax = 100\nS1 = 20\nS2 = 90\nH1 = 11\nH2 = 22\nH3 = 33\nH4 = 44\n' "${e#* }" > "$WORK/envs/${e%% *}/secrets.sops/gate.conf"
  done
  printf '%s\n' "$(pk otherserver)" > "$WORK/envs/other/gate/server.pub"
  echo "GATE_DEVICE_SUBNET=10.99.0.0/24" >> "$WORK/envs/other/env.properties"
  printf 'creation_rules:\n  - age: age1test\n' > "$WORK/.sops.yaml"
}
# The machine "box" as a peer of an environment's gate: an operator's address, in the network of
# devices that dial several gates.
add_box() { # <env> [address]
  gate "$1" add-peer box --role operator --address "${2:-10.99.0.20}" --public-key "$MPUB" --no-apply >/dev/null
}
refused() { # <description> <text the refusal must hold> <peer.sh args...>: refused, and no machine contacted
  local d="$1" want="$2" out; shift 2
  reset_log
  if out="$("$TOOL" "$@" 2>&1)"; then fail "$d: was not refused"; return; fi
  if [[ "$out" != *"$want"* ]]; then fail "$d: refused with another message: $out"; return; fi
  check "$d" [ "$(ssh_calls)" = 0 ]
}

# --- 1. refused before any machine is contacted -------------------------------------------------
echo "== 1. refused calls"
fresh_envs
refused "an unknown command" "Unknown command: check" box check --env fake --ssh-host $M
refused "a name that is not a peer name" "Peer name:" Box up --env fake --ssh-host $M
refused "--iface with a character an interface cannot have" "--iface:" box up --env fake --iface 'gate;id' --ssh-host $M
refused "--iface too long" "--iface:" box up --env fake --iface gatepeer0123456 --ssh-host $M
refused "--iface with down: it could name an interface that is not the tunnel's" "--iface goes with up only" box down --confirm box --iface gate0 --ssh-host $M
refused "--iface with status" "--iface goes with up only" box status --iface gate0 --ssh-host $M
refused "no --ssh-host" "--ssh-host is needed" box up --env fake
refused "--ssh-host with an option in it" "Not a host address" box status --ssh-host "-oProxyCommand=id"
refused "--ssh-user with a shell character" "not a login name" box status --ssh-host $M --ssh-user 'a;id'
refused "an environment that is not there" "/nowhere/env.properties" box up --env nowhere --ssh-host $M
refused "--env that is a path" "Not an environment name" box up --env ../fake --ssh-host $M
refused "the same environment twice" "--env fake is there twice" box up --env fake --env other --env fake --ssh-host $M
refused "up without --env" "up needs --env" box up --ssh-host $M
refused "host-setup without --env" "host-setup needs --env" box host-setup --ssh-host $M
refused "an unknown flag" "Unknown flag: --restart" box up --env fake --restart --ssh-host $M
refused "down without --confirm" "--confirm box" box down --ssh-host $M
refused "down with another name" "--confirm box" box down --confirm fake --ssh-host $M
refused "--ssh-port that is no number" "--ssh-port: not a port" box status --ssh-host $M --ssh-port ssh
refused "--ssh-port above the last port" "--ssh-port: not a port" box status --ssh-host $M --ssh-port 65536
refused "--ssh-port 0" "--ssh-port: not a port" box status --ssh-host $M --ssh-port 0
refused "--ssh-port with an option in it" "--ssh-port: not a port" box status --ssh-host $M --ssh-port '22 -oProxyCommand=id'
refused "--allow-in with status: it would change nothing there" "--allow-in goes with up only" box status --allow-in 22 --ssh-host $M
refused "--allow-in with down" "--allow-in goes with up only" box down --confirm box --allow-in 22 --ssh-host $M
refused "--allow-in with host-setup" "--allow-in goes with up only" box host-setup --env fake --allow-in 22 --ssh-host $M
refused "--allow-in without a list" "--allow-in needs a list of tcp ports" box up --env fake --ssh-host $M --allow-in
refused "--allow-in: a name is not a port" "--allow-in: tcp ports with commas" box up --env fake --allow-in ssh --ssh-host $M
refused "--allow-in: no protocol (the ports are tcp)" "--allow-in: tcp ports with commas" box up --env fake --allow-in tcp/22 --ssh-host $M
refused "--allow-in: no range" "--allow-in: tcp ports with commas" box up --env fake --allow-in 8000:8100 --ssh-host $M
refused "--allow-in: a shell character" "--allow-in: tcp ports with commas" box up --env fake --allow-in '22;id' --ssh-host $M
refused "--allow-in: an empty entry" "--allow-in: tcp ports with commas" box up --env fake --allow-in 22,,80 --ssh-host $M
refused "--allow-in: more than 15 ports" "at most 15" box up --env fake --allow-in 1,2,3,4,5,6,7,8,9,10,11,12,13,14,15,16 --ssh-host $M
refused "--allow-in: port 0" "--allow-in: not a port: 0" box up --env fake --allow-in 22,0 --ssh-host $M
refused "--allow-in: above the last port" "--allow-in: not a port: 65536" box up --env fake --allow-in 65536 --ssh-host $M
refused "--allow-in: the same port twice, written two ways" "--allow-in: 22 is there twice" box up --env fake --allow-in 22,8080,022 --ssh-host $M
bins="$WORK/bins"; mkdir -p "$bins"
refused "--binaries: a directory without the files" "no amneziawg-go in" box host-setup --env fake --binaries "$bins" --ssh-host $M
printf 'go\n' > "$bins/amneziawg-go"; printf 'tool\n' > "$bins/awg"
(cd "$bins" && sha256sum amneziawg-go > SHA256SUMS)
refused "--binaries: checksums that do not name both files" "SHA256SUMS has no line for awg" box host-setup --env fake --binaries "$bins" --ssh-host $M
(cd "$bins" && sha256sum amneziawg-go awg > SHA256SUMS)
printf 'changed\n' > "$bins/awg"
refused "--binaries: a file that does not match its checksum" "does not match its SHA256SUMS" box host-setup --env fake --binaries "$bins" --ssh-host $M
(cd "$bins" && sha256sum amneziawg-go awg > SHA256SUMS)

# --- 2. host-setup ------------------------------------------------------------------------------
echo "== 2. host-setup"
fresh_envs; reset_log
out="$(STUB_SSH_OUT="[peer] public key: $MPUB" peer box host-setup --env fake --env other)" || fail "host-setup failed: $out"
check "one ssh call, to root at --ssh-host, running bash -s and nothing else" [ "$(cat "$STUB_LOG.ssh")" = "root@$M | bash -s" ]
check "the script on stdin parses" bash -n "$STUB_LOG.stdin.1"
check "no secret of a gate is read" [ "$(sops_calls)" = 0 ]
check "nothing is copied without --binaries" [ ! -s "$STUB_LOG.rsync" ]
check "prints the public key the machine gave" contains "$out" "[peer] public key: $MPUB"
check "a peer no environment has: the add-peer call, with what is still to choose" contains "$out" "tools/gate/gate.sh fake add-peer box --role <operator, node, host or target> --public-key $MPUB [--address <its address, the same in every gate>] [--ports <list>]"
check "... one call for every --env" contains "$out" "tools/gate/gate.sh other add-peer box --role <operator, node, host or target> --public-key $MPUB"
out="$(STUB_SSH_OUT="[peer] public key: $MPUB" peer gpu host-setup --env fake)"
line="tools/gate/gate.sh fake add-peer gpu --role node --public-key $MPUB --ports tcp/9696 --replace"
check "a peer that is there with another key: the call that replaces the key and keeps the rest" contains "$out" "$line"
read -r -a words <<<"$line"
(cd "$REPO" && "${words[@]}" --no-apply >/dev/null 2>&1) || fail "gate.sh did not take the printed call"
check "gate.sh takes the printed call: the key is replaced, role, address and ports stay" contains "$(cat "$WORK/envs/fake/gate/peers")" "gpu node 10.90.0.51 $MPUB tcp/9696"
out="$(STUB_SSH_OUT="[peer] public key: $MPUB" peer gpu host-setup --env fake)"
check "a peer that is there with this key: said so, no call printed" bash -c '[[ "$1" == *"gpu is in the peers of fake with this key"* && "$1" != *add-peer* ]]' _ "$out"
reset_log
if out="$(peer box host-setup --env fake)"; then fail "host-setup went on without a public key from the machine"; else
  check "a machine that gives no public key: refused" contains "$out" "did not answer with a public key"
fi
check "root: the script starts with its values, and ssh is given no port" bash -c '[[ "$(head -n 1 "$1")" == IFACE=* && "$(cat "$2")" != *" -p "* ]]' _ "$STUB_LOG.stdin.1" "$STUB_LOG.ssh-args"
reset_log; STUB_SSH_OUT="[peer] public key: $MPUB" peer box host-setup --env fake --binaries "$bins" >/dev/null
check "--binaries: copied to a staging directory on the machine" contains "$(cat "$STUB_LOG.rsync")" "$bins/amneziawg-go $bins/awg $bins/SHA256SUMS root@$M:/usr/local/lib/infra-gate-peer/staging/"
check "... and the machine checks them again before it installs" bash -c '[[ "$(cat "$1")" == *"STAGED=true"* && "$(cat "$1")" == *"sha256sum -c --quiet SHA256SUMS"* ]]' _ "$STUB_LOG.stdin.2"
reset_log; STUB_SSH_OUT="[peer] public key: $MPUB" peer box host-setup --env fake --binaries "$bins" --ssh-port 2222 >/dev/null
check "--ssh-port: every ssh call gets the port, in front of the login" [ "$(grep -c -- " -p 2222 root@$M " "$STUB_LOG.ssh-args")" = "$(ssh_calls)" ]
check "--ssh-port: the ssh of rsync gets it too" contains "$(cat "$STUB_LOG.rsync")" "-p 2222"

# A login that is not root. sudo is given programs and never a shell: a sudoers file may forbid one.
remote() { sed -n "${1}s/^[^|]* | //p" "$STUB_LOG.ssh"; } # <n>: what the n-th ssh call ran on the machine
no_shell_from_sudo() { ! grep -Eq 'sudo( -[a-zA-Z]+)* +(/[a-z/]*/)?((ba|a|da|z|k|c)?sh|su|env)( |;|$)' <<<"$1"; }
reset_log; STUB_SSH_OUT="[peer] public key: $MPUB" peer box host-setup --env fake --ssh-user admin >/dev/null
cmd="$(remote 1)"
check "another login: one call, to that login" [ "$(ssh_calls) $(cut -d' ' -f1 "$STUB_LOG.ssh")" = "1 admin@$M" ]
check "another login: the script becomes a file of root's that only root can read, and sudo runs that file" bash -c '[[ "$1" == *"sudo -n install -m 0700 -o 0 -g 0 \"\$d/run\" /usr/local/lib/infra-gate-peer/run;"* && "$1" == *"sudo -n /usr/local/lib/infra-gate-peer/run < /dev/null"* ]]' _ "$cmd"
check "another login: the file is removed after the run, whatever came of it" contains "$cmd" 'rc=0; sudo -n /usr/local/lib/infra-gate-peer/run < /dev/null || rc=$?; sudo -n rm -f /usr/local/lib/infra-gate-peer/run; exit $rc'
check "another login: sudo is given no shell" no_shell_from_sudo "$cmd"
check "... (the check itself finds one: sudo -n bash -s, sudo sh -c, sudo /bin/ash)" eval '! no_shell_from_sudo "sudo -n bash -s" && ! no_shell_from_sudo "x; sudo sh -c id" && ! no_shell_from_sudo "sudo -n /bin/ash"'
check "another login: sudo never waits for a password" [ "$(grep -o 'sudo ' <<<"$cmd" | wc -l)" = "$(grep -o 'sudo -n ' <<<"$cmd" | wc -l)" ]
check "another login: the script says what runs it, and parses" bash -c '[[ "$(head -n 1 "$1")" == "#!/usr/bin/env bash" ]] && bash -n "$1"' _ "$STUB_LOG.stdin.1"
reset_log; STUB_SSH_OUT="[peer] public key: $MPUB" peer box host-setup --env fake --binaries "$bins" --ssh-user admin --ssh-port 2222 >/dev/null
cmd="$(remote 1)"
check "another login, --binaries: no rsync; the files travel as a tar stream on stdin" bash -c '[[ ! -s "$1" && "$(tar -tf "$2" | LC_ALL=C sort | tr "\n" " ")" == "SHA256SUMS amneziawg-go awg " ]]' _ "$STUB_LOG.rsync" "$STUB_LOG.stdin.1"
check "... install puts them into the staging directory as root's, and sudo is given no shell" bash -c '[[ "$1" == *"sudo -n install -d -m 0700 -o 0 -g 0 /usr/local/lib/infra-gate-peer/staging;"* && "$1" == *"sudo -n install -m 0755 -o 0 -g 0 \"\$d/amneziawg-go\" \"\$d/awg\" \"\$d/SHA256SUMS\" /usr/local/lib/infra-gate-peer/staging/"* ]]' _ "$cmd"
check "... no shell there either" no_shell_from_sudo "$cmd$(remote 2)"
check "... and the machine checks them again before it installs" bash -c '[[ "$(cat "$1")" == *"STAGED=true"* && "$(cat "$1")" == *"sha256sum -c --quiet SHA256SUMS"* ]]' _ "$STUB_LOG.stdin.2"
check "... --ssh-port reaches both calls" [ "$(grep -c -- " -p 2222 admin@$M " "$STUB_LOG.ssh-args")" = 2 ]
cp "$STUB_LOG.stdin.1" "$WORK/staged.tar"; staging_cmd="$cmd"

# --- 3. up refuses ------------------------------------------------------------------------------
echo "== 3. up refuses"
only_key_read() { [[ "$(ssh_calls)" == 1 && "$(tail -n 1 "$STUB_LOG.stdin.1")" == public_key ]]; }
up_refused() { # <description> <text> <peer.sh args...>: refused after the public key was read; nothing was sent
  local d="$1" want="$2" out; shift 2
  reset_log
  if out="$(STUB_SSH_OUT="${ANSWER-$MPUB}" peer "$@")"; then fail "$d: was not refused"; return; fi
  if [[ "$out" != *"$want"* ]]; then fail "$d: refused with another message: $out"; return; fi
  check "$d" only_key_read
}
fresh_envs
up_refused "a peer that is not in the environment's file" "box is not in the peers of fake. First: tools/gate/gate.sh fake add-peer box --role <operator, node, host or target> --public-key $MPUB" box up --env fake
up_refused "a peer that is there with another key" "worker1 is in the peers of fake with another public key than the machine has. First: tools/gate/gate.sh fake add-peer worker1 --role node --public-key $MPUB --replace" worker1 up --env fake
add_box fake
up_refused "a peer that one of the environments lacks" "box is not in the peers of other" box up --env fake --env other
ANSWER="no key here" up_refused "a machine that gives no public key" "did not answer with a public key" box up --env fake
ANSWER="" up_refused "a machine that gives nothing" "did not answer with a public key" box up --env fake
add_box other 10.99.0.21
up_refused "another address in another gate" "box is 10.99.0.20 in fake and 10.99.0.21 in other: a device has one address in every gate" box up --env fake --env other
fresh_envs; add_box fake
sed -i.bak 's|^GATE_SUBNET=.*|GATE_SUBNET=10.90.0.0/24|' "$WORK/envs/other/env.properties"; add_box other
up_refused "two gates with the same network" "10.90.0.0/24 is behind two of the gates" box up --env fake --env other
fresh_envs; add_box fake; add_box other; rm -f "$WORK/envs/other/gate/server.pub"
up_refused "a gate that was never made" "No tunnel settings for box from the gate of other" box up --env fake --env other
fresh_envs; add_box fake; add_box other; sed -i.bak 's/^Jc = 5$/Jc = 6/' "$WORK/envs/other/secrets.sops/gate.conf"
up_refused "gates with different obfuscation settings" "The gate of other has other obfuscation settings than the gate of fake" box up --env fake --env other
fresh_envs; add_box fake; rm -f "$WORK/envs/fake/secrets.sops/gate.conf"
up_refused "a gate without its settings" "No tunnel settings for box from the gate of fake" box up --env fake

# --- 4. up: what goes to the machine ------------------------------------------------------------
echo "== 4. what goes to the machine"
fresh_envs; add_box fake; add_box other
sent() { # <peer.sh args...>: an "up" with the machine's public key as the answer; sets prelude
  reset_log
  STUB_SSH_OUT="$MPUB" peer "$@" >/dev/null || fail "refused: $*"
  prelude="$(sed '/^set -euo pipefail$/,$d' "$STUB_LOG.stdin.$(ssh_calls)")"
}
value() { (eval "$prelude"; printf '%s' "${!1}"); }
params=$'Jc = 5\nJmin = 50\nJmax = 100\nS1 = 20\nS2 = 90\nH1 = 11\nH2 = 22\nH3 = 33\nH4 = 44'
fake_gate=$'[Peer]\n# gate of fake\nPublicKey = '"$(pk server)"$'\nEndpoint = 192.0.2.10:51900\nAllowedIPs = 10.90.0.0/24\nPersistentKeepalive = 25'
other_gate=$'[Peer]\n# gate of other\nPublicKey = '"$(pk otherserver)"$'\nEndpoint = gate.other.example.com:51901\nAllowedIPs = 10.91.0.0/24\nPersistentKeepalive = 25'
sent box up --env fake
check "two ssh calls, both bash -s and nothing else" [ "$(cat "$STUB_LOG.ssh")" = "root@$M | bash -s"$'\n'"root@$M | bash -s" ]
check "the first one only reads the public key" [ "$(tail -n 2 "$STUB_LOG.stdin.1")" = $'need_tools awg\npublic_key' ]
check "the script on stdin parses" bash -n "$STUB_LOG.stdin.2"
conf="$(value CONF_B64 | base64 -d)"
check "the settings of one gate: a placeholder for the key, the obfuscation settings, the gate" [ "$conf" = "# Managed by infra-skills tools/gate/peer.sh."$'\n[Interface]\n'"$PLACEHOLDER"$'\n'"$params"$'\n\n'"$fake_gate" ]
check "... and nothing awg does not take (the address and the MTU are the helper's)" bash -c '[[ "$1" != *"Address ="* && "$1" != *"MTU ="* ]]' _ "$conf"
check "the interface settings for the unit's helper" [ "$(value ENV_B64 | base64 -d)" = $'IFACE=gatep0\nADDRESS=10.99.0.20/32\nMTU=1280\nROUTES="10.90.0.0/24"\nROUTE_PROTO=187' ]
unit="$(value UNIT_B64 | base64 -d)"
check "the unit: the tun device first, amneziawg-go in the foreground, then the helper" contains "$unit" $'ExecStartPre=/usr/local/lib/infra-gate-peer/peer-apply tun\nExecStart=/usr/local/bin/amneziawg-go -f gatep0\nExecStartPost=/usr/local/lib/infra-gate-peer/peer-apply start\n'
check "the unit: the helper once more after the tunnel stopped" contains "$unit" $'\nExecStopPost=/usr/local/lib/infra-gate-peer/peer-apply stop\nRestart=always'
check "the unit: before k3s, started at boot" bash -c '[[ "$1" == *"Before=k3s-agent.service k3s.service"* && "$1" == *"WantedBy=multi-user.target"* ]]' _ "$unit"
# What systemd 219 (2015) knows of these; a directive that came later must not get into the unit.
check "the unit: no section or directive that an old systemd (219) lacks" [ "$(grep -v -e '^#' -e '^$' <<<"$unit" | sed 's/=.*/=/' | LC_ALL=C sort -u | tr '\n' ' ')" = "After= Before= Description= Environment= ExecStart= ExecStartPost= ExecStartPre= ExecStopPost= Restart= RestartSec= Type= WantedBy= Wants= [Install] [Service] [Unit] " ]
helper_sent="$(value APPLY_B64 | base64 -d)"
check "the helper parses" bash -n <(printf '%s\n' "$helper_sent")
check "without --allow-in the machine script is told of no filter" [ -z "$(value ALLOW_IN)" ]
check "the machine is told which public key the files were checked for" [ "$(value MACHINE_KEY)" = "$MPUB" ]
check "one secret is read: the settings of the gate" [ "$(sops_calls)" = 1 ]
check "the key of the gate is in nothing that is sent" lacks "$(cat "$STUB_LOG".stdin.*; echo "$conf")" "$PRIVATE"

sent box up --env fake --allow-in 8080,022
check "--allow-in: one more line in the helper's settings, the ports in the order given" [ "$(value ENV_B64 | base64 -d)" = $'IFACE=gatep0\nADDRESS=10.99.0.20/32\nMTU=1280\nROUTES="10.90.0.0/24"\nROUTE_PROTO=187\nALLOW_IN="8080 22"' ]
check "--allow-in: the machine script is told, to look for iptables before it writes" [ "$(value ALLOW_IN)" = "8080 22" ]
check "--allow-in: the unit and its helper are the same with it and without" [ "$(value UNIT_B64 | base64 -d)$(value APPLY_B64 | base64 -d)" = "$unit$helper_sent" ]

sent box up --env fake --env other
conf="$(value CONF_B64 | base64 -d)"
check "two gates: one [Interface], and a [Peer] for each" [ "$conf" = "# Managed by infra-skills tools/gate/peer.sh."$'\n[Interface]\n'"$PLACEHOLDER"$'\n'"$params"$'\n\n'"$fake_gate"$'\n\n'"$other_gate" ]
check "two gates: a route for the network behind each" contains "$(value ENV_B64 | base64 -d)" 'ROUTES="10.90.0.0/24 10.91.0.0/24"'
check "two gates: the settings of both are read, to compare them" bash -c '[[ "$(wc -l < "$1" | tr -d " ")" == 2 && "$(cat "$1")" == *"/fake/secrets.sops/gate.conf"*"/other/secrets.sops/gate.conf" ]]' _ "$STUB_LOG.sops"
check "two gates: no key of either is sent" bash -c '[[ "$1" != *"$2"* && "$1" != *"$3"* ]]' _ "$(cat "$STUB_LOG".stdin.*; echo "$conf")" "$PRIVATE" "$OTHER_PRIVATE"
sent box up --env other --env fake
check "the other order: the [Interface] part comes from the first --env" contains "$(cat "$STUB_LOG.sops")" "/other/secrets.sops/gate.conf"
check "... and the gates follow in the order given" contains "$(value CONF_B64 | base64 -d)" "$other_gate"$'\n\n'"$fake_gate"

gate fake add-peer worker1 --role node --public-key "$(pk old)" --replace --no-apply >/dev/null
gate fake remove-peer box --no-apply >/dev/null
gate fake add-peer worker1 --role node --public-key "$MPUB" --replace --no-apply >/dev/null
sent worker1 up --env fake --iface wg9
check "a node: its address, and a route for every network the gate lets it send to" [ "$(value ENV_B64 | base64 -d)" = $'IFACE=wg9\nADDRESS=10.90.0.50/32\nMTU=1280\nROUTES="10.90.0.0/24 10.99.0.0/24"\nROUTE_PROTO=187' ]
check "--iface names the interface in the unit" contains "$(value UNIT_B64 | base64 -d)" "ExecStart=/usr/local/bin/amneziawg-go -f wg9"
reset_log; peer box status >/dev/null
check "status: one call, no --env needed, no secret read" [ "$(ssh_calls)$(sops_calls)" = 10 ]
reset_log; out="$(peer box down --confirm box --env fake)"
prelude="$(sed '/^set -euo pipefail$/,$d' "$STUB_LOG.stdin.1")"
check "down: one call, the key is to stay" [ "$(ssh_calls)$(value FORGET_KEY)" = 1false ]
check "down: no remove-peer call is printed while the key stays" lacks "$out" "remove-peer"
reset_log; out="$(peer box down --confirm box --forget-key --env fake --env other)"
prelude="$(sed '/^set -euo pipefail$/,$d' "$STUB_LOG.stdin.1")"
check "down --forget-key is passed on" [ "$(value FORGET_KEY)" = true ]
check "down --forget-key: the remove-peer call for every --env" contains "$out" $'tools/gate/gate.sh fake remove-peer box\ntools/gate/gate.sh other remove-peer box'

# --- 5. the machine scripts, against stand-ins --------------------------------------------------
echo "== 5. the machine scripts"
# GATE_PEER_ROOT stands in front of the system paths that the helper and the tun check use.
export STUB_HOST="$WORK/machine" GATE_PEER_ETC_DIR="$WORK/machine/etc" GATE_PEER_ROOT="$WORK/machine/root"
leaks=0
# The machine's tools. iptables is a stand-in that logs every call, unless FW=none: then the
# machine has none (when this machine has one, the checks that need that are skipped).
host_path() { if [[ "${FW:-}" == none ]]; then echo "$HERE/peer-hoststubs:$HERE/hoststubs:$PATH"; else echo "$HERE/peer-fwstubs:$HERE/peer-hoststubs:$HERE/hoststubs:$PATH"; fi; }
# Every iptables call of every run below is kept, to look at them all at the end.
keep_fw_calls() { grep -E '^iptables(-restore)? ' "$STUB_LOG.host" >> "$WORK/fw-calls" || true; }
: > "$WORK/fw-calls"
# The script as it went to the machine (the last ssh call), with the paths of this test and the
# stand-ins on PATH. What it prints is kept, so that a key in it would be found. TUN names the
# device the script looks for (default: one that is there). For a login that is not root the
# script goes the way it goes there: through what the tool gave the login's shell to run.
machine() { # <the machine's answer to the tool> <peer.sh args...>: prints the machine script's output
  local answer="$1" rc=0 cmd; shift
  reset_log
  STUB_SSH_OUT="$answer" peer "$@" > "$WORK/tool-out" || { echo "the tool refused: $(cat "$WORK/tool-out")"; return 1; }
  sed -e '/^export LC_ALL=C PATH=/d' \
      -e "s|^ETC_DIR=.*|ETC_DIR=$STUB_HOST/etc|" -e "s|^LIB_DIR=.*|LIB_DIR=$STUB_HOST/lib|" \
      -e "s|^TUN_DEV=.*|TUN_DEV=${TUN:-/dev/null}|" -e "s|^UNIT_PATH=.*|UNIT_PATH=$STUB_HOST/systemd/infra-gate-peer.service|" \
      "$STUB_LOG.stdin.$(ssh_calls)" > "$WORK/machine-script.sh"
  cmd="$(remote "$(ssh_calls)")"
  if [[ "$cmd" == "bash -s" ]]; then
    PATH="$(host_path)" bash "$WORK/machine-script.sh" > "$WORK/machine-out" 2>&1 || rc=$?
  else
    PATH="$(host_path)" bash -c "${cmd//\/usr\/local\/lib\/infra-gate-peer/$STUB_HOST/lib}" < "$WORK/machine-script.sh" > "$WORK/machine-out" 2>&1 || rc=$?
  fi
  keep_fw_calls
  cat "$WORK/machine-out"
  # The private key may be in the machine's own files and nowhere else: not in what was sent, not
  # in what the machine printed, not in a command line there (the stand-ins log every one).
  if grep -rlF "$MPRIV" "$WORK" | grep -v "^$STUB_HOST/" >/dev/null; then leaks=$((leaks + 1)); fi
  return "$rc"
}
dump() { # <env...>: the tunnel as "awg show dump" prints it, the first line with the private key
  local e
  printf '%s\t%s\t40000\toff\n' "$MPRIV" "$MPUB"
  for e in "$@"; do
    case "$e" in
      fake) printf '%s\t(none)\t192.0.2.10:51900\t10.90.0.0/24\t1700000000\t10\t20\t25\n' "$(pk server)" ;;
      other) printf '%s\t(none)\t192.0.2.20:51901\t10.91.0.0/24\t0\t0\t148\t25\n' "$(pk otherserver)" ;;
    esac
  done
}
mode() { "$HERE/hoststubs/stat" -c %a "$1"; }
files() { (cd "$STUB_HOST" && find etc lib systemd -type f | sort | tr '\n' ' '); }

fresh_envs
rm -rf "$STUB_HOST"; mkdir -p "$STUB_HOST/systemd"; echo 40000 > "$STUB_HOST/want-port"; echo "$MPRIV" > "$STUB_HOST/genkey"
out="$(machine "[peer] public key: $MPUB" box host-setup --env fake)" || fail "host-setup failed: $out"
check "host-setup: the key is made on the machine, for root only" [ "$(cat "$STUB_HOST/etc/key")$(mode "$STUB_HOST/etc/key")$(mode "$STUB_HOST/etc")" = "${MPRIV}600700" ]
check "host-setup: prints the public key" contains "$out" "[peer] public key: $MPUB"
check "host-setup: says which tools it found" contains "$out" "awg: awg stand-in"
pk another > "$STUB_HOST/genkey"
out="$(machine "[peer] public key: $MPUB" box host-setup --env fake)" || fail "a second host-setup failed: $out"
check "host-setup again: the key stays, no new one is made" bash -c '[[ "$(cat "$1/etc/key")" == "$2" && "$3" == *"stays as it is"* && "$(cat "$4")" != *"awg genkey"* ]]' _ "$STUB_HOST" "$MPRIV" "$out" "$STUB_LOG.host"
check "host-setup again: the same public key" contains "$out" "[peer] public key: $MPUB"

add_box fake
# The key on the machine is not the one the peers files were checked for: nothing is written.
cp "$STUB_HOST/etc/key" "$WORK/key.kept"; pk another > "$STUB_HOST/etc/key"
if out="$(machine "$MPUB" box up --env fake)"; then fail "up went on with another key on the machine"; else
  check "another key on the machine than was checked: refused there, nothing written" bash -c '[[ "$1" == *"nothing changed"* && ! -e "$2/etc/peer.conf" && ! -e "$2/systemd/infra-gate-peer.service" ]]' _ "$out" "$STUB_HOST"
fi
cp "$WORK/key.kept" "$STUB_HOST/etc/key"; rm -f "$WORK/key.kept"

: > "$STUB_HOST/ufw"; dump fake > "$STUB_HOST/dump"
out="$(machine "$MPUB" box up --env fake)" || fail "a first up failed: $out"
log="$(cat "$STUB_LOG.host")"
check "first up: the settings are for root only" [ "$(mode "$STUB_HOST/etc/peer.conf")$(mode "$STUB_HOST/etc/peer.env")" = 600600 ]
check "first up: the machine put its own key where the placeholder was" bash -c '[[ "$(cat "$1")" == *$'"'"'[Interface]\nPrivateKey = '"'"'"$2"$'"'"'\nJc = 5\n'"'"'* && "$(cat "$1")" != *"<the private key"* && "$(grep -c "^\[Peer\]" "$1")" == 1 ]]' _ "$STUB_HOST/etc/peer.conf" "$MPRIV"
check "first up: helper and unit are in place" bash -c '[[ -x "$1/lib/peer-apply" && -s "$1/systemd/infra-gate-peer.service" ]]' _ "$STUB_HOST"
check "first up: the unit is enabled and started, not restarted" bash -c '[[ "$1" == *"systemctl daemon-reload"* && "$1" == *"systemctl enable infra-gate-peer.service"* && "$1" == *"systemctl start infra-gate-peer.service"* && "$1" != *"systemctl restart"* ]]' _ "$log"
check "first up: ufw lets the interface in, and no port is opened" bash -c '[[ "$1" == *"ufw allow in on gatep0 comment infra-gate-peer"* && "$1" != *"/udp"* ]]' _ "$log"
check "first up: says what it did" contains "$out" "up: gatep0 10.99.0.20/32, 1 gate(s); changed: peer.conf peer.env peer-apply infra-gate-peer.service"

# The stand-in systemctl does not run the unit: give the tunnel the state the unit would.
echo 10.99.0.20/32 > "$STUB_HOST/addr"; printf '10.90.0.0/24 scope link\n' > "$STUB_HOST/routes"
: > "$WORK/marker"
out="$(machine "$MPUB" box up --env fake)" || fail "a second up failed: $out"
log="$(cat "$STUB_LOG.host")"
check "second up: nothing changed" contains "$out" "changed: nothing"
check "second up: no file was written again" [ -z "$(find "$STUB_HOST/etc" "$STUB_HOST/lib" "$STUB_HOST/systemd" -type f -newer "$WORK/marker")" ]
check "second up: applied without a restart, the gate is not cut" bash -c '[[ "$1" == *"awg syncconf gatep0"* && "$1" != *"systemctl restart"* && "$1" != *"systemctl start"* && "$1" != *"awg setconf"* && "$1" != *"daemon-reload"* ]]' _ "$log"
check "second up: address and routes that are right are left alone" bash -c '[[ "$1" != *"address flush"* && "$1" != *"route del"* ]]' _ "$log"

# A second gate on the same interface.
add_box other; dump fake other > "$STUB_HOST/dump"
out="$(machine "$MPUB" box up --env fake --env other)" || fail "up with a second gate failed: $out"
log="$(cat "$STUB_LOG.host")"
check "a gate added: the settings change, the unit and its helper do not" contains "$out" "2 gate(s); changed: peer.conf peer.env"
check "a gate added: applied without a restart" bash -c '[[ "$1" == *"awg syncconf gatep0"* && "$1" != *"systemctl restart"* && "$1" != *"systemctl start"* && "$1" != *"awg setconf"* ]]' _ "$log"
check "a gate added: the tunnel got both gates and the machine's key" bash -c '[[ "$(grep -c "^\[Peer\]" "$1")" == 2 && "$(cat "$1")" == *"PrivateKey = $2"* ]]' _ "$STUB_HOST/applied" "$MPRIV"
check "a gate added: its route" contains "$log" "ip -4 route replace 10.91.0.0/24 dev gatep0 proto 187"
printf '10.90.0.0/24 scope link\n10.91.0.0/24 scope link\n' > "$STUB_HOST/routes"

out="$(machine "" box status)" || fail "status failed: $out"
check "status: the unit and the interface with its address" contains "$out" $'[peer] unit: active, enabled\n[peer] interface: gatep0 10.99.0.20/32'
check "status: a gate with its last handshake and what passed" bash -c '[[ "$1" =~ "gate fake: 192.0.2.10:51900, handshake "[0-9]+" s ago, received 10 B, sent 20 B" ]]' _ "$out"
check "status: a gate that never answered" contains "$out" "gate other: 192.0.2.20:51901, handshake never, received 0 B, sent 148 B"
check "status changes nothing" bash -c '[[ "$1" != *syncconf* && "$1" != *setconf* && "$1" != *"systemctl start"* && "$1" != *"ufw allow"* && "$1" != *"route replace"* ]]' _ "$(cat "$STUB_LOG.host")"

# The first gate leaves.
dump other > "$STUB_HOST/dump"
out="$(machine "$MPUB" box up --env other)" || fail "up without the first gate failed: $out"
log="$(cat "$STUB_LOG.host")"
check "a gate taken away: its route goes, the other stays" bash -c '[[ "$1" == *"ip -4 route del 10.90.0.0/24 dev gatep0 proto 187"* && "$1" != *"route del 10.91."* ]]' _ "$log"
check "a gate taken away: applied without a restart" bash -c '[[ "$1" == *"awg syncconf gatep0"* && "$1" != *"systemctl restart"* && "$(grep -c "^\[Peer\]" "$2")" == 1 ]]' _ "$log" "$STUB_HOST/applied"
printf '10.91.0.0/24 scope link\n' > "$STUB_HOST/routes"

# Another interface name is another unit: that needs a restart.
out="$(machine "$MPUB" box up --env other --iface wg9)" || fail "up --iface failed: $out"
log="$(cat "$STUB_LOG.host")"
check "another interface: the unit changed, so the tunnel restarts" bash -c '[[ "$1" == *"changed: peer.env infra-gate-peer.service"* && "$2" == *"systemctl daemon-reload"* && "$2" == *"systemctl restart infra-gate-peer.service"* ]]' _ "$out" "$log"
check "another interface: ufw lets the new one in and no longer the old one" bash -c '[[ "$1" == *"ufw allow in on wg9 comment infra-gate-peer"* && "$1" == *"ufw delete allow in on gatep0"* ]]' _ "$log"
out="$(machine "" box status)" || fail "status failed: $out"
check "status finds the interface that is installed, without --iface" contains "$out" "[peer] interface: wg9 10.99.0.20/32"

# The unit's helper.
helper() { local rc=0; reset_log; PATH="$(host_path)" "$STUB_HOST/lib/peer-apply" "$@" 2>&1 || rc=$?; keep_fw_calls; return "$rc"; }
echo 10.99.0.9/32 > "$STUB_HOST/addr"; printf '10.91.0.0/24 scope link\n10.77.0.0/24 scope link\n10.77.1.1 scope link\n' > "$STUB_HOST/routes"
helper start >/dev/null
log="$(cat "$STUB_LOG.host")"
check "helper start: waits for the tunnel, then gives it the settings" bash -c '[[ "$(grep -n "awg show wg9" <<<"$1" | head -n 1 | cut -d: -f1)" -lt "$(grep -n "awg setconf wg9 " <<<"$1" | cut -d: -f1)" ]]' _ "$log"
check "helper start: a wrong address is replaced" bash -c '[[ "$1" == *"ip -4 address flush dev wg9"* && "$1" == *"ip -4 address add 10.99.0.20/32 dev wg9"* ]]' _ "$log"
check "helper start: MTU and up" contains "$log" "ip link set dev wg9 mtu 1280 up"
check "helper start: it looks at routes of its own only" contains "$log" "ip -4 route show dev wg9 proto 187"
check "helper start: stale routes of its own go, a wanted one stays" bash -c '[[ "$1" == *"route del 10.77.0.0/24 dev wg9 proto 187"* && "$1" == *"route del 10.77.1.1/32 dev wg9 proto 187"* && "$1" == *"route replace 10.91.0.0/24 dev wg9 proto 187"* && "$1" != *"route del 10.91."* ]]' _ "$log"
rm -f "$STUB_HOST/port"
if out="$(helper start)"; then fail "helper start went on without a tunnel"; else check "helper start: no tunnel after the wait is an error" contains "$out" "did not open wg9"; fi
if out="$(helper nonsense)"; then fail "helper took an unknown mode"; else ok "helper: an unknown mode is refused"; fi
if grep -qF "$MPRIV" "$STUB_LOG.host"; then leaks=$((leaks + 1)); fi

echo 40000 > "$STUB_HOST/port"
out="$(machine "" box down --confirm box)" || fail "down failed: $out"
log="$(cat "$STUB_LOG.host")"
check "down: the unit is stopped and disabled, the interface and the ufw rule go" bash -c '[[ "$1" == *$'"'"'systemctl stop infra-gate-peer.service\nsystemctl disable infra-gate-peer.service\n'"'"'* && "$1" == *"ip link del dev wg9"* && "$1" == *"ufw delete allow in on wg9"* ]]' _ "$log"
check "down: no 'disable --now', which an old systemctl does not know" lacks "$log" "--now"
check "down: nothing is left but the key" [ "$(files)" = "etc/key " ]
check "down: the key is the one it was, and the message says it stays" bash -c '[[ "$(cat "$1/etc/key")" == "$2" && "$3" == *"the private key stays in"* ]]' _ "$STUB_HOST" "$MPRIV" "$out"
out="$(machine "" box down --confirm box)" || fail "a second down failed: $out"
check "down again: nothing left to do, no error" contains "$out" "the tunnel is down and removed"
out="$(machine "[peer] public key: $MPUB" box host-setup --env fake)" || fail "host-setup after down failed: $out"
check "after down the machine still has its key: the same public key" contains "$out" "[peer] public key: $MPUB"
out="$(machine "" box down --confirm box --forget-key)" || fail "down --forget-key failed: $out"
check "down --forget-key: the key is gone, and the message says where the peer is still listed" bash -c '[[ ! -e "$1/etc" && "$2" == *"take this peer out of the peers file of every gate"* ]]' _ "$STUB_HOST" "$out"
check "a machine without --allow-in is never asked for its firewall: no iptables call so far" [ ! -s "$WORK/fw-calls" ]

# A machine as new, for the parts below, with a tun device where the unit's helper looks for it.
new_machine() {
  rm -rf "$STUB_HOST"; mkdir -p "$STUB_HOST/systemd" "$GATE_PEER_ROOT/run" "$GATE_PEER_ROOT/dev/net"
  ln -s /dev/null "$GATE_PEER_ROOT/dev/net/tun"
  echo 40000 > "$STUB_HOST/want-port"; echo "$MPRIV" > "$STUB_HOST/genkey"; dump fake > "$STUB_HOST/dump"
  echo 10.99.0.20/32 > "$STUB_HOST/addr"; printf '10.90.0.0/24 scope link\n' > "$STUB_HOST/routes"
}

# A login that is not root. What the tool gave the login's shell runs here as it is, against a
# stand-in sudo that refuses a shell, as a sudoers file may.
new_machine
if out="$(PATH="$(host_path)" sudo -n sh -c true 2>&1)"; then fail "the stand-in sudo ran a shell"; else ok "the stand-in sudo refuses a shell, so a call that needs one fails below"; fi
out="$(machine "[peer] public key: $MPUB" box host-setup --env fake --ssh-user admin)" || fail "host-setup as another login failed: $out"
log="$(cat "$STUB_LOG.host")"
check "another login, host-setup: the key is made, for root only" [ "$(cat "$STUB_HOST/etc/key")$(mode "$STUB_HOST/etc/key")" = "${MPRIV}600" ]
check "another login: sudo ran install, the file and rm, and nothing else" [ "$(sed -n 's/^sudo -n //p' <<<"$log" | sed -e "s|^$STUB_HOST/lib/run .*|the-file|" -e "s|^$STUB_HOST/lib/run\$|the-file|" | cut -d' ' -f1 | tr '\n' ' ')" = "install install the-file rm " ]
check "another login: the file was root's alone while it was there, and is gone after the run" bash -c '[[ "$1" == *"sudo -n install -m 0700 -o 0 -g 0 "*"/run $2/lib/run"* && ! -e "$2/lib/run" ]]' _ "$log" "$STUB_HOST"
out="$(machine "$MPUB" box up --env fake --ssh-user admin)" || fail "up as another login failed: $out"
check "another login, up: the tunnel is set up as for root" bash -c '[[ "$1" == *"up: gatep0 10.99.0.20/32, 1 gate(s); changed: peer.conf peer.env peer-apply infra-gate-peer.service"* && "$(cat "$2/etc/peer.conf")" == *"PrivateKey = $3"* && ! -e "$2/lib/run" ]]' _ "$out" "$STUB_HOST" "$MPRIV"
out="$(machine "" box status --ssh-user admin)" || fail "status as another login failed: $out"
check "another login, status" contains "$out" "[peer] interface: gatep0 10.99.0.20/32"
pk another > "$STUB_HOST/genkey"; cp "$STUB_HOST/etc/key" "$WORK/key.kept"; pk another > "$STUB_HOST/etc/key"
if out="$(machine "$MPUB" box up --env fake --ssh-user admin)"; then fail "another login: a refusal on the machine was lost"; else
  check "another login: a refusal on the machine comes back as one, and the file is gone all the same" bash -c '[[ "$1" == *"nothing changed"* && ! -e "$2/lib/run" ]]' _ "$out" "$STUB_HOST"
fi
cp "$WORK/key.kept" "$STUB_HOST/etc/key"; rm -f "$WORK/key.kept"
# The binaries: the tar stream of part 2, through what the tool gave the login's shell for it.
reset_log
PATH="$(host_path)" bash -c "${staging_cmd//\/usr\/local\/lib\/infra-gate-peer/$STUB_HOST/lib}" < "$WORK/staged.tar" > "$WORK/machine-out" 2>&1 || fail "staging as another login failed: $(cat "$WORK/machine-out")"
check "another login, --binaries: the files are in a staging directory for root only" [ "$(cd "$STUB_HOST/lib/staging" && find . -type f | LC_ALL=C sort | tr '\n' ' ')$(mode "$STUB_HOST/lib/staging")" = "./SHA256SUMS ./amneziawg-go ./awg 700" ]
check "... as they left: they match their checksums there" bash -c 'cd "$1/lib/staging" && sha256sum -c --quiet SHA256SUMS' _ "$STUB_HOST"
check "... sudo ran rm and install for them, and nothing else" [ "$(sed -n 's/^sudo -n //p' "$STUB_LOG.host" | cut -d' ' -f1 | tr '\n' ' ')" = "rm install install install " ]
out="$(machine "" box down --confirm box --forget-key --ssh-user admin)" || fail "down as another login failed: $out"
check "another login, down --forget-key: the key and the settings are gone" [ ! -e "$STUB_HOST/etc" ]

# The tun device. The helper looks under GATE_PEER_ROOT; the stand-in modprobe knows the modules
# of modprobe-has, the stand-in insmod loads a file that is there.
new_machine; : > "$STUB_HOST/unit-runs-helper"
TUN_NODE="$GATE_PEER_ROOT/dev/net/tun"
no_tun() { rm -rf "${GATE_PEER_ROOT:?}/dev" "${GATE_PEER_ROOT:?}/proc" "${GATE_PEER_ROOT:?}/lib" "$STUB_HOST/modprobe-has" "$STUB_HOST/no-node"; }
out="$(machine "[peer] public key: $MPUB" box host-setup --env fake)" || fail "host-setup failed: $out"
# The machine script finds a device; where the unit's helper looks there is none, as after a reboot.
no_tun; echo tun > "$STUB_HOST/modprobe-has"
out="$(machine "$MPUB" box up --env fake)" || fail "up failed: $out"
check "up: the unit's helper ran as the unit runs it, the tun check before the tunnel" bash -c '[[ "$1" == *"up: gatep0"* && "$2" == *"systemctl start infra-gate-peer.service"*"modprobe tun"*"awg setconf gatep0"* && -c "$3" ]]' _ "$out" "$(cat "$STUB_LOG.host")" "$TUN_NODE"
no_tun; mkdir -p "$GATE_PEER_ROOT/dev/net"; ln -s /dev/null "$TUN_NODE"
out="$(helper tun)" || fail "helper tun failed with the device there: $out"
check "helper tun: a device that is there is left alone, no module is asked for" [ ! -s "$STUB_LOG.host" ]
no_tun; echo tun > "$STUB_HOST/modprobe-has"
out="$(helper tun)" || fail "helper tun failed with a module to load: $out"
check "helper tun: no device: modprobe loads the module, and the device is there" bash -c '[[ -c "$1" && "$(cat "$2")" == "modprobe tun" ]]' _ "$TUN_NODE" "$STUB_LOG.host"
no_tun; mkdir -p "$GATE_PEER_ROOT/lib/modules"; : > "$GATE_PEER_ROOT/lib/modules/tun.ko"
out="$(helper tun)" || fail "helper tun failed with a module file: $out"
check "helper tun: a modprobe that does not find it: insmod with the module's file" bash -c '[[ -c "$1" && "$(cat "$2")" == "modprobe tun"$'"'"'\n'"'"'"insmod $3/lib/modules/tun.ko" ]]' _ "$TUN_NODE" "$STUB_LOG.host" "$GATE_PEER_ROOT"
no_tun; echo tun > "$STUB_HOST/modprobe-has"; : > "$STUB_HOST/no-node"
out="$(helper tun)" || fail "helper tun failed with a module that makes no node: $out"
check "helper tun: the module loads and nothing makes the node: mknod, with the number the kernel names" bash -c '[[ -c "$1" && "$(cat "$2")" == "modprobe tun"$'"'"'\n'"'"'"mknod -m 0666 $1 c 10 200" ]]' _ "$TUN_NODE" "$STUB_LOG.host"
no_tun
if out="$(helper tun)"; then fail "helper tun went on without a tun driver"; else
  check "helper tun: no module that loads: an error, and no node is made for a driver that is not there" bash -c '[[ "$1" == *"no /dev/net/tun, and no tun module that loads"* && ! -e "$2" && "$(cat "$3")" != *mknod* ]]' _ "$out" "$TUN_NODE" "$STUB_LOG.host"
fi
rm -f "$STUB_HOST/etc/peer.env"; no_tun; echo tun > "$STUB_HOST/modprobe-has"
out="$(helper tun)" || fail "helper tun needs settings: $out"
if out="$(helper start)"; then fail "helper start went on without settings"; else check "the helper: tun needs no settings, start does" contains "$out" "no settings in"; fi
# The machine scripts with a device that is missing.
new_machine; no_tun
if out="$(TUN="$TUN_NODE" machine "[peer] public key: $MPUB" box host-setup --env fake)"; then fail "host-setup went on without a tun driver"; else
  check "host-setup: no device and no module: refused before anything is made" bash -c '[[ "$1" == *"no tun module that loads: the userspace tunnel cannot run on this machine"* && ! -e "$2/etc" && ! -e "$2/lib" ]]' _ "$out" "$STUB_HOST"
fi
echo tun > "$STUB_HOST/modprobe-has"
out="$(TUN="$TUN_NODE" machine "[peer] public key: $MPUB" box host-setup --env fake)" || fail "host-setup failed with a module to load: $out"
check "host-setup: no device, a module that loads: loaded, and it says so" bash -c '[[ -c "$1" && "$2" == *"was not there: loaded the tun module. The tunnel'"'"'s unit does the same before every start"* && "$2" == *"public key: $3"* ]]' _ "$TUN_NODE" "$out" "$MPUB"
out="$(TUN="$TUN_NODE" machine "[peer] public key: $MPUB" box host-setup --env fake)" || fail "a second host-setup failed: $out"
check "host-setup again: the device is there, nothing is loaded and nothing is said of it" bash -c '[[ "$1" != *"was not there"* && "$(cat "$2")" != *modprobe* ]]' _ "$out" "$STUB_LOG.host"
rm -f "$STUB_HOST/unit-runs-helper"; no_tun
if out="$(TUN="$TUN_NODE" machine "$MPUB" box up --env fake)"; then fail "up went on without a tun device"; else
  check "up: no device and no module: refused, nothing written" bash -c '[[ "$1" == *"run host-setup first"* && ! -e "$2/etc/peer.conf" && ! -e "$2/systemd/infra-gate-peer.service" ]]' _ "$out" "$STUB_HOST"
fi
echo tun > "$STUB_HOST/modprobe-has"
out="$(TUN="$TUN_NODE" machine "$MPUB" box up --env fake)" || fail "up failed with a module to load: $out"
check "up after a reboot that lost the device: the module is loaded again" bash -c '[[ -c "$1" && "$2" == *"up: gatep0"* ]]' _ "$TUN_NODE" "$out"
check "none of this asked the machine for its firewall" [ ! -s "$WORK/fw-calls" ]

# --allow-in. The stand-in iptables keeps INPUT in ipt-input and a chain in ipt-chain.<name>; the
# stand-in systemctl runs the unit's helper as the unit does.
CHAIN=INFRA-GATE-PEER
new_machine; : > "$STUB_HOST/unit-runs-helper"
jumps() { grep -c -- "-j $CHAIN\$" "$STUB_HOST/ipt-input" || true; }
chain_rules() { cat "$STUB_HOST/ipt-chain.$CHAIN" 2>/dev/null || echo "no chain"; }
rules_for() { printf '%s\n' "-m conntrack --ctstate ESTABLISHED,RELATED -j ACCEPT" "-p icmp --icmp-type echo-request -j ACCEPT"; local p; for p in "$@"; do echo "-p tcp --dport $p -j ACCEPT"; done; echo "-j DROP"; }
# Rules of the machine's own in INPUT: they must be there, in their order, after everything.
OWN_RULES=$'-i lo -j ACCEPT\n-p tcp -m tcp --dport 5000 -j ACCEPT\n-j SOME-OTHER-CHAIN'
printf '%s\n' "$OWN_RULES" > "$STUB_HOST/ipt-input"
out="$(machine "[peer] public key: $MPUB" box host-setup --env fake)" || fail "host-setup failed: $out"
if (PATH="$HERE/peer-hoststubs:$HERE/hoststubs:$PATH"; command -v iptables >/dev/null 2>&1); then
  echo "skip  this machine has an iptables: the check of a machine without one is left out"
elif out="$(FW=none machine "$MPUB" box up --env fake --allow-in 8080,22)"; then fail "up --allow-in went on without iptables"; else
  check "--allow-in on a machine without iptables: refused, nothing written, no tunnel without its filter" bash -c '[[ "$1" == *"no iptables on the machine: --allow-in needs iptables; nothing changed"* && ! -e "$2/etc/peer.conf" && ! -e "$2/systemd/infra-gate-peer.service" && "$(cat "$3")" != *"systemctl start"* ]]' _ "$out" "$STUB_HOST" "$STUB_LOG.host"
fi
out="$(machine "$MPUB" box up --env fake --allow-in 8080,22)" || fail "a first up --allow-in failed: $out"
log="$(cat "$STUB_LOG.host")"
check "--allow-in: up says what the machine admits" contains "$out" "[peer] filter: from the tunnel this machine admits replies, ping and tcp 8080 22"
check "--allow-in: the chain: replies, ping, the ports, and nothing else passes" [ "$(chain_rules)" = "$(rules_for 8080 22)" ]
check "--allow-in: one jump for the interface, in front of the machine's own rules, which stay" [ "$(cat "$STUB_HOST/ipt-input")" = "-i gatep0 -j $CHAIN"$'\n'"$OWN_RULES" ]
check "--allow-in: the rules are loaded in one piece, other chains are not flushed" [ "$(grep -c '^iptables-restore -w --noflush$' <<<"$log")" = 1 ]
check "--allow-in: the filter is there before the tunnel has its settings and its address" bash -c '[[ "$1" == *"iptables -w -I INPUT 1 -i gatep0 -j $2"*"awg setconf gatep0"*"ip link set dev gatep0"* ]]' _ "$log" "$CHAIN"
check "--allow-in: a note that the chain was made" [ -e "$GATE_PEER_ROOT/run/infra-gate-peer.filter" ]
: > "$WORK/marker"
out="$(machine "$MPUB" box up --env fake --allow-in 8080,22)" || fail "a second up --allow-in failed: $out"
log="$(cat "$STUB_LOG.host")"
check "--allow-in, second up: nothing changed, no restart" bash -c '[[ "$1" == *"changed: nothing"* && "$2" == *"awg syncconf gatep0"* && "$2" != *"systemctl restart"* && "$2" != *"systemctl start"* ]]' _ "$out" "$log"
check "--allow-in, second up: still one jump and the same rules; no jump was added or taken away" bash -c '[[ "$1" == 1 && "$2" == "$3" && "$4" != *"-I INPUT"* && "$4" != *"-D INPUT"* ]]' _ "$(jumps)" "$(chain_rules)" "$(rules_for 8080 22)" "$log"
out="$(machine "$MPUB" box up --env fake --allow-in 22)" || fail "up with other ports failed: $out"
check "--allow-in with other ports: the chain follows, without a restart" bash -c '[[ "$1" == *"changed: peer.env"* && "$1" == *"ping and tcp 22"* && "$2" == "$3" && "$4" == 1 && "$5" != *"systemctl restart"* ]]' _ "$out" "$(chain_rules)" "$(rules_for 22)" "$(jumps)" "$(cat "$STUB_LOG.host")"
out="$(machine "" box status)" || fail "status failed: $out"
check "status: names the filter" contains "$out" "[peer] filter: from the tunnel this machine admits replies, ping and tcp 22"
check "status changes nothing in the filter" bash -c '[[ "$1" != *iptables-restore* && "$1" != *"-I INPUT"* && "$1" != *"-D INPUT"* && "$1" != *" -F "* && "$1" != *" -X "* ]]' _ "$(cat "$STUB_LOG.host")"
# Something else wrote INPUT again and the jump is lost.
printf '%s\n' "$OWN_RULES" > "$STUB_HOST/ipt-input"
out="$(machine "" box status)" || fail "status failed: $out"
check "status: a jump that is lost is said loudly" contains "$out" "[peer] filter: NOT in place, and tcp 22 is wanted: 'up' puts it back"
out="$(machine "$MPUB" box up --env fake --allow-in 22)" || fail "up after a lost jump failed: $out"
check "up puts a lost jump back, in front" [ "$(cat "$STUB_HOST/ipt-input")" = "-i gatep0 -j $CHAIN"$'\n'"$OWN_RULES" ]
# A rule is missing from the chain.
sed -i.bak '$d' "$STUB_HOST/ipt-chain.$CHAIN"; rm -f "$STUB_HOST/ipt-chain.$CHAIN.bak"
out="$(machine "" box status)" || fail "status failed: $out"
check "status: a chain without its last rule is not in place" contains "$out" "filter: NOT in place"
# Jumps too many: one for an interface of before, one twice.
{ echo "-i old0 -j $CHAIN"; echo "-i gatep0 -j $CHAIN"; cat "$STUB_HOST/ipt-input"; } > "$WORK/input"; cp "$WORK/input" "$STUB_HOST/ipt-input"
out="$(machine "$MPUB" box up --env fake --allow-in 22)" || fail "up with jumps too many failed: $out"
check "up: one jump is left, for this interface, the chain is whole again, the machine's own rules stay" bash -c '[[ "$1" == "-i gatep0 -j $2"$'"'"'\n'"'"'"$3" && "$4" == "$5" ]]' _ "$(cat "$STUB_HOST/ipt-input")" "$CHAIN" "$OWN_RULES" "$(chain_rules)" "$(rules_for 22)"
# Another interface name: the unit changes, the tunnel restarts, and the filter goes with it.
out="$(machine "$MPUB" box up --env fake --iface wg9 --allow-in 22)" || fail "up --iface with --allow-in failed: $out"
check "another interface: the jump is for the new one only" [ "$(cat "$STUB_HOST/ipt-input")" = "-i wg9 -j $CHAIN"$'\n'"$OWN_RULES" ]
check "another interface: the old filter went when the tunnel stopped, before the new one came" bash -c '[[ "$1" == *"iptables -w -D INPUT -i gatep0 -j $2"*"iptables -w -X $2"*"iptables -w -I INPUT 1 -i wg9 -j $2"* ]]' _ "$(cat "$STUB_LOG.host")" "$CHAIN"
# The unit stops: nothing of the filter is left. It starts: all of it is back.
out="$(helper stop)" || fail "helper stop failed: $out"
check "helper stop: the jump, the chain and the note are gone, the machine's own rules stay" bash -c '[[ "$1" == "$2" && "$3" == "no chain" && ! -e "$4/run/infra-gate-peer.filter" ]]' _ "$(cat "$STUB_HOST/ipt-input")" "$OWN_RULES" "$(chain_rules)" "$GATE_PEER_ROOT"
out="$(helper stop)" || fail "a second helper stop failed: $out"
check "helper stop again: nothing to do, and the machine is not asked for its tables" [ ! -s "$STUB_LOG.host" ]
out="$(helper start)" || fail "helper start failed: $out"
check "helper start: the filter is back" bash -c '[[ "$1" == "-i wg9 -j $2"$'"'"'\n'"'"'"$3" && "$4" == "$5" ]]' _ "$(cat "$STUB_HOST/ipt-input")" "$CHAIN" "$OWN_RULES" "$(chain_rules)" "$(rules_for 22)"
# A kernel that loads nothing by itself: the helper loads what the rules need, by name.
helper stop >/dev/null
printf '%s\n' ip_tables iptable_filter xt_conntrack xt_tcpudp > "$STUB_HOST/ipt-needs-modules"
printf '%s\n' ip_tables xt_conntrack > "$STUB_HOST/modprobe-has"
mkdir -p "$GATE_PEER_ROOT/lib/modules"; : > "$GATE_PEER_ROOT/lib/modules/iptable_filter.ko"
if out="$(helper start)"; then fail "helper start went on without a filter"; else
  check "helper start: a filter that cannot be made is an error, and the tunnel gets no settings" bash -c '[[ "$1" != *"awg setconf"* && "$2" == 0 ]]' _ "$(cat "$STUB_LOG.host")" "$(jumps)"
fi
helper stop >/dev/null || fail "helper stop after a start that failed"
check "helper stop after a start that failed: nothing is left" bash -c '[[ "$1" == "$2" && ! -e "$3/run/infra-gate-peer.filter" ]]' _ "$(cat "$STUB_HOST/ipt-input")" "$OWN_RULES" "$GATE_PEER_ROOT"
: > "$GATE_PEER_ROOT/lib/modules/xt_tcpudp.ko"
out="$(helper start)" || fail "helper start failed with modules to load: $out"
log="$(cat "$STUB_LOG.host")"
check "helper start: the modules are loaded, modprobe first and insmod with the file after it" bash -c '[[ "$1" == *"modprobe ip_tables"* && "$1" == *"insmod $2/lib/modules/iptable_filter.ko"* && "$1" == *"insmod $2/lib/modules/xt_tcpudp.ko"* && "$(grep -c "^iptables-restore" <<<"$1")" == 2 ]]' _ "$log" "$GATE_PEER_ROOT"
check "... and the filter is in place" bash -c '[[ "$1" == 1 && "$2" == "$3" ]]' _ "$(jumps)" "$(chain_rules)" "$(rules_for 22)"
rm -f "$STUB_HOST/ipt-needs-modules"
# An "up" without the option takes the filter away, and says so.
out="$(machine "$MPUB" box up --env fake --iface wg9)" || fail "up without --allow-in failed: $out"
check "up without --allow-in: the filter goes, and the message says what was there" contains "$out" "[peer] filter: gone. This 'up' had no --allow-in (before: tcp 22); the gate alone decides what reaches this machine"
check "... the jump, the chain and the note are gone, the machine's own rules stay, no restart" bash -c '[[ "$1" == "$2" && "$3" == "no chain" && ! -e "$4/run/infra-gate-peer.filter" && "$5" != *"systemctl restart"* ]]' _ "$(cat "$STUB_HOST/ipt-input")" "$OWN_RULES" "$(chain_rules)" "$GATE_PEER_ROOT" "$(cat "$STUB_LOG.host")"
check "... and the helper's settings name no port" lacks "$(cat "$STUB_HOST/etc/peer.env")" ALLOW_IN
out="$(machine "$MPUB" box up --env fake --iface wg9)" || fail "a second up without --allow-in failed: $out"
check "the next up says nothing of a filter and asks the machine for no table" bash -c '[[ "$1" != *filter* && "$2" != *iptables* ]]' _ "$out" "$(cat "$STUB_LOG.host")"
out="$(machine "" box status)" || fail "status failed: $out"
check "status without a filter says so, and asks for no table" bash -c '[[ "$1" == *"filter: none on this machine; the gate decides what reaches it"* && "$2" != *iptables* ]]' _ "$out" "$(cat "$STUB_LOG.host")"
# down, with a unit that left its filter behind.
out="$(machine "$MPUB" box up --env fake --iface wg9 --allow-in 22,8080)" || fail "up --allow-in before down failed: $out"
check "the filter is back before down" [ "$(jumps)$(chain_rules)" = "1$(rules_for 22 8080)" ]
rm -f "$STUB_HOST/unit-runs-helper"
out="$(machine "" box down --confirm box)" || fail "down with a filter failed: $out"
check "down: the filter goes too, the machine's own rules stay, nothing is left but the key" bash -c '[[ "$1" == "$2" && "$3" == "no chain" && ! -e "$4/run/infra-gate-peer.filter" && "$5" == "etc/key " ]]' _ "$(cat "$STUB_HOST/ipt-input")" "$OWN_RULES" "$(chain_rules)" "$GATE_PEER_ROOT" "$(files)"
# Every iptables call of this run: INPUT is read, and written for a jump to the chain only; the
# only chain that is read, emptied or deleted is the tool's own.
allowed="^(iptables-restore -w --noflush|iptables -w -S INPUT|iptables -w -[CD] INPUT -i [a-z0-9]+ -j $CHAIN|iptables -w -I INPUT 1 -i [a-z0-9]+ -j $CHAIN|iptables -w -[SFX] $CHAIN)\$"
check "iptables was called, and never for anything but INPUT's jump and the tool's own chain" bash -c '[[ -s "$1" ]] && ! grep -Evq -- "$2" "$1"' _ "$WORK/fw-calls" "$allowed"
check "the private key was never anywhere but in the machine's own files" [ "$leaks" = 0 ]

# --- 6. shellcheck ------------------------------------------------------------------------------
echo "== 6. shellcheck"
if command -v shellcheck >/dev/null 2>&1; then
  check "tools/gate/peer.sh" shellcheck -x "$TOOL"
  check "the new stand-ins and the two test files" shellcheck "$HERE"/peer-hoststubs/* "$HERE"/peer-fwstubs/* "$HERE"/peer-live/* "$HERE/hoststubs/systemctl" "$HERE/stubs/ssh" "$HERE/peer-run.sh" "$HERE/peer-live.sh"
  part_of() { awk -v p="$1" -v e="$2" '$0 == "read -r -d \x27\x27 " p " <<\x27" e "\x27 || true" { on = 1; next } on && $0 == e { exit } on { print }' "$TOOL"; }
  # The helper as it went to the machine in part 4: its three parts, put together.
  printf '%s\n' "$helper_sent" > "$WORK/peer-apply.sh"
  check "the unit's helper is there, with the tun check in it" bash -c '[[ "$(wc -l < "$1")" -gt 80 && "$(cat "$1")" == *"tun_device() {"* ]]' _ "$WORK/peer-apply.sh"
  check "the unit's helper" shellcheck "$WORK/peer-apply.sh"
  for part in HOST_SETUP PUBLIC_KEY UP STATUS DOWN; do
    { echo '#!/usr/bin/env bash'; part_of REMOTE_LIB REMOTE_EOF; part_of TUN_LIB TUN_EOF; part_of "$part" REMOTE_EOF; } > "$WORK/$part.sh"
    check "machine script $part is there" [ "$(wc -l < "$WORK/$part.sh")" -gt 20 ]
    # The values the machine script reads arrive in the prelude (SC2154); some are used by one part only.
    check "machine script $part" shellcheck -e SC2154,SC2034,SC2317,SC2329 "$WORK/$part.sh"
  done
else
  echo "skip  shellcheck is not installed"
fi

echo
if [[ $failures -gt 0 ]]; then echo "$failures check(s) FAILED"; exit 1; fi
echo "all checks passed"
