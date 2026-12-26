# The gate

The **gate** of an environment is a VPN end on the server itself: an
[AmneziaWG](https://docs.amnezia.org/documentation/amnezia-wg/) tunnel that your own devices,
worker nodes and backup targets dial. It replaces a hosted mesh VPN for the private side of a
cluster: SSH and kubectl for operators, the links between a server and its workers, the way to a
backup target.

- It runs on the host, outside Kubernetes, as a userspace `amneziawg-go` process under systemd.
  It needs no kernel module, so a kernel update cannot break it, and it starts before k3s.
- Peers dial the server. The server dials nobody, and two servers have no tunnel between them. A
  device that must reach two environments is a peer of both gates.
- A firewall table of its own says what each kind of peer may reach. Everything else that enters
  or leaves the tunnel is dropped.
- There is no controller, no account and no page that hands out keys. The list of peers is a file
  in the envs repo, reviewed like any other change, and `tools/gate/gate.sh` puts it on the server.

```bash
tools/gate/gate.sh prod init                    # once: the server's key, on this machine, encrypted
tools/gate/gate.sh prod render                  # what would go onto the host; contacts nothing
tools/gate/gate.sh prod host-setup --binaries ~/gate-binaries
tools/gate/gate.sh prod add-peer laptop --role operator --public-key <key> --no-apply
tools/gate/gate.sh prod up
tools/gate/gate.sh prod status
tools/gate/gate.sh prod check                   # host against files; exits 1 on any difference
tools/gate/gate.sh prod client-config laptop    # the settings for the peer's own side
tools/gate/gate.sh prod remove-peer laptop
tools/gate/gate.sh prod down --confirm prod
```

## The gate's files

```
envs/<env>/
  env.properties            # GATE_* keys (below)
  gate/peers                # who may dial: names, tunnel addresses, public keys. Committed.
  gate/server.pub           # the server's public key. Committed.
  secrets.sops/gate.conf    # the server's private key and the obfuscation settings. Encrypted.
```

`env.properties`:

| Key | Meaning |
| --- | --- |
| `GATE_PORT` | UDP port the gate listens on. Required; there is no default. Prefer one below 32768: Linux gives the ports from 32768 up to outgoing connections, and a program that holds the port when the gate starts delays the start (the helper tries for 5 seconds, then systemd starts the unit again). |
| `GATE_SUBNET` | The gate's own network, a /24 such as `10.90.0.0/24`. Required. Give every environment another one. |
| `GATE_DEVICE_SUBNET` | Optional /24 for devices that dial several gates with one address (a laptop, a backup target). The same in every environment. |
| `GATE_ADDRESS` | The server's address in the tunnel. Default: `.1` of `GATE_SUBNET`. |
| `GATE_MTU` | 1280 to 1420. Default 1280, which fits every path. |
| `GATE_IFACE` | Interface name on the host. Default `gate0`. |
| `GATE_ENDPOINT` | The name or address peers dial. Default `EXTERNAL_IP`. |

The settings come from this file only; a variable in your shell does not change them.

Choose a port that nothing else on the server will want. 443/udp passes most networks, but it is
the port of HTTP/3: a gate on it means no HTTP/3 for the sites of that server.

## Peers

One line a peer in `gate/peers`:

```
# name      role      address      public key                                    ports
laptop      operator  10.99.0.10   <44 characters>
worker1     node      10.90.0.50   <44 characters>
gpu         node      10.90.0.51   <44 characters>                               tcp/9696
nas         target    10.99.0.5    <44 characters>                               tcp/22
```

A peer has one address and may send from that address only; the tunnel drops anything else. What
a peer may reach follows from its role:

| Role | The peer may open | The server (and pods on it) may open on the peer |
| --- | --- | --- |
| `operator` | anything on the server; anything on a node, through the server | nothing |
| `node` | on the server: 443 and 6443/tcp, flannel (8472/udp). On another node: flannel only | flannel, kubelet (10250/tcp), node exporter (9100/tcp), and the peer's `ports` |
| `target` | nothing | the peer's `ports`, and no other |

Every peer may ping the server. No peer can use the server as a way out: nothing that arrives
through the tunnel is forwarded to another interface.

- An **operator** is a person's device. It reaches SSH and the Kubernetes API of the server over
  the tunnel, so those need not be open to the internet.
- A **node** is a worker of the cluster. Its address must be in `GATE_SUBNET`.
- A **target** is a machine the server pushes to, such as a backup store. A break-in on the
  target gives no way back into the server.

`add-peer` edits the file and applies it; `remove-peer` takes a peer out, and its tunnel ends at
once. Both leave every other peer's tunnel up. The same call again changes nothing, so a script
can repeat it. A name that exists with another key needs `--replace`: that is how a key is rotated,
and the peer keeps its address. A call that is refused leaves the file as it was.

Without `--address`, a node gets the lowest free address from `.50` to `.250` of `GATE_SUBNET`,
any other peer one from `.10` to `.49`.

## Keys

A private key is made on the machine that uses it and never leaves it.

- **The server's key**: `init` makes it on the operator's machine (openssl), encrypts it with the
  envs repo's sops rules into `secrets.sops/gate.conf`, and deletes the plaintext. Only the public
  key is printed. `up` sends the key to the host inside the script on stdin, never on a command
  line; on the host it is in `/etc/infra-gate/gate.conf`, readable by root only.
- **A peer's key**: make it on the peer (`awg genkey | tee key | awg pubkey`, or the AmneziaWG
  app) and give the public key to `add-peer`.
- `init --rotate-key` replaces the server's key. Every peer needs the new public key before it
  connects again.

**Obfuscation settings.** AmneziaWG hides the tunnel from networks that block WireGuard with a
set of numbers (`Jc`, `Jmin`, `Jmax`, `S1`, `S2`, `H1`–`H4`) that must be the same on both ends.
`init` draws them; they are in the encrypted file with the key, and `client-config` prints them
for the peer. A peer without them gets no session. A device that dials several gates through one
tunnel interface needs the same numbers on all of them: make the first gate with `init`, the
others with `init --params-from <first env>`.

## A peer's own side

`client-config NAME` prints the settings for the peer, with a placeholder where its private key
goes. The peer may send to:

- an operator: `GATE_SUBNET`;
- a node: `GATE_SUBNET` and `GATE_DEVICE_SUBNET`, so that it can answer operators;
- a target: the server's address alone.

The output works as it is with `awg-quick` and with the AmneziaWG apps. For a device that is
already a peer of another gate, `--peer-only` prints the `[Peer]` section to add to the interface
it has. Every peer keeps its tunnel open with a packet every 25 seconds, so a peer behind NAT
stays reachable from the server.

## On the host

`host-setup` checks the TUN device, installs `nftables` when it is missing, and with
`--binaries DIR` installs `amneziawg-go` and `awg` into `/usr/local/bin`. `DIR` holds the two
binaries and a `SHA256SUMS` file; the checksums are checked on your machine and again on the host.
`tools/gate/build-binaries.sh DIR [--arch amd64|arm64]` makes that directory: it builds both programs
from source at pinned commits, in containers on your machine (needs docker), statically linked so
they run on any Linux of that architecture.

`up` puts these on the host and replaces only what differs:

| Path | What |
| --- | --- |
| `/etc/infra-gate/gate.conf` | the key, the obfuscation settings, the port, the peers |
| `/etc/infra-gate/gate.nft` | the firewall table `inet infra_gate` |
| `/etc/infra-gate/gate.env` | interface, address, MTU, routes |
| `/usr/local/lib/infra-gate/gate-apply` | the helper the unit calls |
| `/etc/systemd/system/infra-gate.service` | the unit |

The unit loads the firewall table before the interface exists, so there is no moment with a
tunnel and no rules. The new table is checked with `nft -c` before any file is replaced: a table
the host does not accept changes nothing. The table is the gate's own; other tables, ufw and the
rules of k3s are not touched. When ufw is active, `up` opens the gate's port and the interface in
it, and `down` takes that back.

On a running gate `up` applies the differences without a restart. `up --restart` is needed only
when the unit or its helper changed; every tunnel then drops, and a peer is back within seconds of
its next packet.

`check` compares the host with the files: the unit, the port, the address, the MTU, every peer
with its address, and the firewall table (by a digest the table carries). It changes nothing and
exits 1 on any difference, so it fits a cron job or `doctor`. `up` repairs what it finds.

`down --confirm <env>` stops the gate and removes the unit, the settings, the key and the
firewall table. The binaries stay. Workers that reach the cluster over the gate lose it.

## The peer's side on a Linux machine

`tools/gate/peer.sh` sets up the other end on a Linux machine with systemd: a worker node, or a
server that must dial one or more gates. A laptop, a phone or a NAS uses `client-config` and the
AmneziaWG app or `awg-quick` instead.

```bash
tools/gate/peer.sh worker1 host-setup --env prod --binaries ~/gate-binaries --ssh-host <address>
tools/gate/gate.sh prod add-peer worker1 --role node --public-key <the key host-setup printed>
tools/gate/peer.sh worker1 up --env prod --ssh-host <address>
tools/gate/peer.sh worker1 status --ssh-host <address>
tools/gate/peer.sh worker1 down --confirm worker1 --ssh-host <address>
```

The first argument is the peer's name in `gate/peers`. `--ssh-host` is always needed: the
machine's address is in no environment's files. `--ssh-user` and `--ssh-key` work as in `gate.sh`.

`host-setup` checks the TUN device and, with `--binaries DIR`, installs the same two programs the
same way as on the gate's host. It makes the machine's private key in `/etc/infra-gate-peer/key`
when there is none, and prints the public key. The private key is made on the machine and never
leaves it; a second run keeps it. For every `--env` that does not have the peer with this key yet,
`host-setup` prints the `add-peer` call that is still to run.

`up` asks the machine for its public key and refuses unless every `--env` has the peer with that
key. The tunnel settings are what `client-config` prints, so the gate's files say what the peer
may send to. They go to the machine with a placeholder for the private key, and the machine puts
its own key in. `up` puts these on the machine and replaces only what differs:

| Path | What |
| --- | --- |
| `/etc/infra-gate-peer/key` | the machine's private key, from `host-setup` |
| `/etc/infra-gate-peer/peer.conf` | the key, the obfuscation settings, one `[Peer]` section a gate |
| `/etc/infra-gate-peer/peer.env` | interface, address, MTU, routes |
| `/usr/local/lib/infra-gate-peer/peer-apply` | the helper the unit calls |
| `/etc/systemd/system/infra-gate-peer.service` | the unit |

The interface is `gatep0`; `up --iface` gives it another name, and `up` refuses a name that
another interface on the machine has. It has the peer's address and one
route for every network a gate lets the peer send to. The unit starts before k3s, so a worker
finds the interface when its agent starts. The peer listens on no fixed port. There is no firewall
table on this side: the gate decides what reaches the peer. When ufw is active, `up` lets the
interface through it, and `down` takes that back.

A second `up` changes nothing: no restart, no new handshake. Changed settings are applied to the
running tunnel, and a gate that stays keeps its session. Only a changed unit restarts it, as
another interface name does.

**Several gates.** Repeat `--env`. The machine has one interface and one address, and a `[Peer]`
section for every gate:

- The peer has the same address in the file of every gate. That is an address in
  `GATE_DEVICE_SUBNET`, so the peer is an operator or a target there. A node dials one gate.
- The gates have the same obfuscation settings (`init --params-from`). `up` reads them from
  every gate and refuses when they differ: one tunnel has one set.
- Every environment has a `GATE_SUBNET` of its own. `up` refuses when two gates name one network.
- `up` with fewer `--env` takes the gate that is no longer named out of the tunnel.

`status` prints the unit, the interface with its address, and for every gate its endpoint, the age
of the last handshake and the bytes that passed.

`down --confirm <name>` stops the tunnel and removes the unit, the helper and the settings. The
private key and the binaries stay, so a later `up` needs no new `add-peer`. With `--forget-key`
the key goes too; then take the peer out of every gate with `remove-peer`.

## What the gate does not do

- No access by identity: a peer is a key. Who holds the key is the peer. Keep the list short and
  remove a device the day it is lost.
- No DNS. Peers use addresses, or names you publish yourself.
- No relay for peers that cannot reach the server's UDP port, and no direct path between two
  peers: operator-to-node traffic passes the server.
- No key exchange for machines that are created automatically. A cloud node that must join by
  itself needs its key and settings in its first-boot data; what puts them there is outside this
  script.

## Tests

- `tests/gate/run.sh` — no host and no network: stand-ins for ssh, sops and the host's tools.
- `tests/gate/live.sh` — needs docker: the script against real `amneziawg-go`, `awg`, `nft` and
  `ip` in containers, a server and four peers. It checks who reaches what, that adding, removing
  and re-keying one peer leaves the others up, and that `check` finds a peer changed by hand.
  Not covered there: systemd itself (a stand-in runs the unit's lines) and ufw.
- `tests/gate/peer-run.sh` (stand-ins) and `tests/gate/peer-live.sh` (docker: two gates and a
  machine that dials both) — the same two for `tools/gate/peer.sh`.
