# The gate

The **gate** of an environment is a VPN end on the server itself: an
[AmneziaWG](https://docs.amnezia.org/documentation/amnezia-wg/) tunnel that your own devices,
worker nodes, other servers and backup targets dial. It replaces a hosted mesh VPN for the private side of a
cluster: SSH and kubectl for operators, the links between a server and its workers, the way to a
backup target.

- It runs on the host, outside Kubernetes, as a userspace `amneziawg-go` process under systemd.
  It needs no kernel module, so a kernel update cannot break it, and it starts before k3s.
- Peers dial the server. Two gates can be linked: a device that dials one of them then reaches
  the machines of both ([Linked gates](#linked-gates)). Without a link, a device that must reach
  two environments is a peer of both gates.
- A firewall table of its own says what each kind of peer may reach. Everything else that enters
  or leaves the tunnel is dropped.
- There is no controller, no account and no page that hands out keys. The list of peers is a file
  in the envs repo, reviewed like any other change, and `tools/gate/gate.sh` puts it on the server.

```bash
tools/gate/gate.sh prod init                    # once: the server's key, on this machine, encrypted
tools/gate/gate.sh prod render                  # what would go onto the host; contacts nothing
tools/gate/gate.sh prod render --out ~/gate-files   # the same as files in a directory
tools/gate/gate.sh prod host-setup --binaries ~/gate-binaries
tools/gate/gate.sh prod add-peer laptop --role operator --public-key <key> --no-apply
tools/gate/gate.sh prod up
tools/gate/gate.sh prod status
tools/gate/gate.sh prod check                   # host against files; exits 1 on any difference
tools/gate/gate.sh prod client-config laptop    # the settings for the peer's own side
tools/gate/gate.sh prod client-config laptop --exit # ... with all of the device's traffic through the gate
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
| `GATE_DEVICE_SUBNET` | Optional /24 for devices that dial several gates with one address (a laptop, a backup target). The same in every environment. Not for gates that are linked to each other: there a device dials one gate and has an address in that gate's network. |
| `GATE_ADDRESS` | The server's address in the tunnel. Default: `.1` of `GATE_SUBNET`. |
| `GATE_MTU` | 1280 to 1420. Default 1280, which fits every path. |
| `GATE_IFACE` | Interface name on the host. Default `gate0`. |
| `GATE_ENDPOINT` | The name or address peers dial. Default `EXTERNAL_IP`. |
| `GATE_EXIT` | `yes`: operators' devices may send their Internet traffic out through this server ([The exit](#the-exit)). Default `no`. |
| `GATE_EXIT_IFACE` | The interface that traffic leaves by. Default: any but the tunnel; the host's routes decide. |
| `GATE_EXIT_DNS` | The resolvers that `client-config --exit` names: IPv4 addresses with commas between them. Default `1.1.1.1,9.9.9.9`. |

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
web1        host      10.90.0.60   <44 characters>                               tcp/22
nas         target    10.99.0.5    <44 characters>                               tcp/22
```

A peer has one address and may send from that address only; the tunnel drops anything else. What
a peer may reach follows from its role:

| Role | The peer may open | The server (and pods on it) may open on the peer |
| --- | --- | --- |
| `operator` | anything on the server; through the server, anything on a node, a host or a target, and anything behind a link | nothing |
| `node` | on the server: 443 and 6443/tcp, flannel (8472/udp). On another node: flannel only. On a target: the target's `ports` | flannel, kubelet (10250/tcp), node exporter (9100/tcp), and the peer's `ports` |
| `host` | on a target: the target's `ports`. Nothing else | the peer's `ports`, and no other |
| `target` | nothing | the peer's `ports`, and no other |
| `link` | another gate: see [Linked gates](#linked-gates) | |

Every peer may ping the server. An operator does not reach another operator. A port of the
server's tunnel address that the server itself hands to a pod or a container (the ingress on 443,
a port that Docker publishes) counts as a port of the server: who may open it on the server may
open it there, and a node is held to the port it sent to. Nothing else that arrives
through the tunnel is forwarded to another interface of the server, with two exceptions that you
switch on: [the exit](#the-exit) and
[a machine of the server's own network](#a-machine-of-the-servers-own-network).

- An **operator** is a person's device. It reaches SSH and the Kubernetes API of the server over
  the tunnel, so those need not be open to the internet.
- A **node** is a worker of the cluster. Its address must be in `GATE_SUBNET`.
- A **host** is a server that is a device of this gate and no part of its cluster. Operators
  reach it on every port. It reaches a target's `ports` (its backups) and nothing else: no node,
  no other host, and of the gate's server only a ping. Its address must be in `GATE_SUBNET`.
- A **target** is a machine that servers push to, such as a backup store: the gate's server, its
  nodes and its hosts open the target's `ports`, an operator anything on it. A break-in on the
  target gives no way back into any of them.

`add-peer` edits the file and applies it; `remove-peer` takes a peer out, and its tunnel ends at
once. Both leave every other peer's tunnel up. The same call again changes nothing, so a script
can repeat it. A name that exists with another key needs `--replace`: that is how a key is rotated,
and the peer keeps its address. A call that is refused leaves the file as it was.

Without `--address`, a node or a host gets the lowest free address from `.50` to `.250` of `GATE_SUBNET`,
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
tunnel interface needs the same numbers on all of them, and so do two gates that are linked: make
the first gate with `init`, the others with `init --params-from <first env>`.

## A peer's own side

`client-config NAME` prints the settings for the peer, with a placeholder where its private key
goes. The peer may send to:

- an operator or a target: `GATE_SUBNET` and the networks behind the gate's links;
- a node or a host: the same and `GATE_DEVICE_SUBNET`, so that it can answer operators that have
  an address there. A target does not answer such an operator through the gate.

A link has no settings of this kind: `client-config` prints the call for the other gate's
environment. `client-config NAME --exit` is in [The exit](#the-exit).

The output works as it is with `awg-quick` and with the AmneziaWG apps. For a device that is
already a peer of another gate, `--peer-only` prints the `[Peer]` section to add to the interface
it has. Every peer keeps its tunnel open with a packet every 25 seconds, so a peer behind NAT
stays reachable from the server.

## Linked gates

A few gates, and every other machine dials one of them: a device that connects to one gate then
reaches the machines of all of them. For that the gates are peers of each other, with the role
`link`:

```
# name   role    address      public key or @link   networks, or ports    where to dial
hub      link    10.91.0.1    <44 characters>       10.91.0.0/24          gate.example.com:51901
store    target  10.91.0.20   @hub                  tcp/22
```

```bash
tools/gate/gate.sh prod add-peer hub --role link --public-key <the other gate's key> \
  --address 10.91.0.1 --networks 10.91.0.0/24 --endpoint gate.example.com:51901
tools/gate/gate.sh prod client-config hub       # prints the add-peer call for the other gate's environment
tools/gate/gate.sh prod add-peer store --role target --behind hub --address 10.91.0.20 --ports tcp/22
```

- The address is the other gate's own address in its tunnel. The networks are what is behind that
  gate: its `GATE_SUBNET`, and any other network that it routes. This gate sends those networks
  into the tunnel and accepts nothing else from it.
- One side dials: the one whose line ends with the other's address and port. It keeps the path
  open with a packet every 25 seconds. The other side's line has no such field, and it waits. A
  gate behind NAT or with a changing address is the one that dials. A name in that field is looked
  up when the settings are loaded, not later: prefer an address.
- Both gates need the same obfuscation settings: `init --params-from`.
- A target of the other gate is named here with `@hub` in place of a key, with the address it has
  there and its ports. That lets this gate's server, nodes and hosts open those ports.
  `remove-peer` refuses to take a link out while a target is behind it.

What passes between two gates:

- An operator of one gate reaches the other gate's server, nodes, hosts and targets, on any port.
- A node or a host of one gate reaches a target of the other, on the target's ports.
- Nothing else. A host does not reach a host, and nobody reaches an operator.
- A gate does not pass on from one link to another. With three gates, link each to each.

**Trust.** Each gate judges what its own peers send: only it knows which of them is an operator.
What arrives over a link is let through to the receiving gate's server, nodes, hosts and targets,
never to its operators and never out through its exit. So whoever takes over one gate reaches on
the other what an operator reaches. Link only gates that you run yourself.

**One way there and back.** The firewall follows connections, so a connection must pass the same
gates in both directions. It does, because every machine has one address, in the network of the
one gate it dials, and a network is behind one gate only. The script refuses what breaks that and
one environment can see: a network behind a link that overlaps `GATE_SUBNET`,
`GATE_DEVICE_SUBNET` or a network of another link; a link whose address is in none of its
networks; a target behind a link with an address outside that link's networks. It cannot see the
other gate's file: that both name each other's networks is yours to check.

A device dials one of the linked gates, not both. `GATE_DEVICE_SUBNET` is for gates without a link
between them; a gate that does not use it can name the other gate's as one more network behind the
link.

## The exit

`GATE_EXIT=yes` in `env.properties`, then `up`: the operators of this gate may send their Internet
traffic out through the server. The server passes it on with its own address (IPv4). Nobody else
gets out: no node, host or target, and nothing that arrives over a link.

`client-config NAME --exit` prints the settings for it: `AllowedIPs = 0.0.0.0/0, ::/0` and a `DNS`
line. Keep both sets of settings on the device and switch between them.

- **IPv6.** The tunnel carries none. `::/0` sends the device's IPv6 traffic into the tunnel, where
  it ends: it is blocked, it does not leave past the tunnel with the device's own address.
- **Names.** The resolvers of the `DNS` line are reached through the tunnel, so lookups leave by
  the exit too.
- **Private addresses.** The exit lets nothing out to private ranges (10.0.0.0/8, 172.16.0.0/12,
  192.168.0.0/16, 100.64.0.0/10, link-local and the like): the server's own network and its
  provider's stay out of reach. The server, the gate's peers and what is behind its links are
  reached as before.
- **Other firewalls on the host** must let packets from the tunnel pass on. `up` does that in
  ufw. Docker sets the host's forwarding policy to drop: there it is yours to allow.

## A machine of the server's own network

A machine that runs no tunnel (a camera, a store without the app) and is in a network the server
is in can get an address of the gate:

```
cam      target  10.90.0.200  lan:192.168.7.20      tcp/80,tcp/554
```

```bash
tools/gate/gate.sh prod add-peer cam --role target --lan 192.168.7.20 --ports tcp/80,tcp/554
```

The gate answers for `10.90.0.200` on those ports, passes them on to `192.168.7.20` and puts the
server's address on them, so the machine needs no route back and no change. Operators, nodes,
hosts, the server and the other gates reach those ports; nothing else of that network is reached.
The machine has no key and no settings. Another gate names it as a target behind the link.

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
| `/etc/infra-gate/gate.env` | interface, address, MTU, routes, whether the gate passes packets on |
| `/usr/local/lib/infra-gate/gate-apply` | the helper the unit calls |
| `/etc/systemd/system/infra-gate.service` | the unit |

The unit loads the firewall table before the interface exists, so there is no moment with a
tunnel and no rules. The new table is checked with `nft -c` before any file is replaced: a table
the host does not accept changes nothing. The table is the gate's own; other tables, ufw and the
rules of k3s are not touched. When ufw is active, `up` opens the gate's port and the interface in
it (for an exit or a machine of the server's network also the way out of the tunnel), and `down`
takes that back.

`render --out DIR` writes the same files into a directory on your machine, with a list of where
each one goes (`FILES`): for a host that `up` cannot reach over SSH. `gate.conf` is written
without the private key. `--with-secret` puts the key in, and refuses a directory inside the envs
repo. [A gate on Home Assistant OS](#a-gate-on-home-assistant-os) is such a host.

On a running gate `up` applies the differences without a restart. `up --restart` is needed only
when the unit or its helper changed; every tunnel then drops, and a peer is back within seconds of
its next packet.

`check` compares the host with the files: the unit, the port, the address, the MTU, every peer
with its address or networks, the firewall table (by a digest the table carries), and that the
host passes packets on when the peers need it. It changes nothing and
exits 1 on any difference, so it fits a cron job or `doctor`. `up` repairs what it finds.

`down --confirm <env>` stops the gate and removes the unit, the settings, the key and the
firewall table. The binaries stay. Workers that reach the cluster over the gate lose it.

## A gate on Home Assistant OS

A box with Home Assistant OS has no systemd unit of yours and no login that `up` could use.
Programs run there as apps (add-ons), each in a container. `tools/gate/haos` is such an app: it
runs a gate from the files that `render --out` writes, in the box's own network, so its peers
reach the box and what the box passes on. The rules are the same table, loaded before the tunnel
exists.

The environment is like any other: `env.properties` with the `GATE_*` keys, `init`, a peers
file. `EXTERNAL_IP` or `GATE_ENDPOINT` is what devices dial: the public address or name of the
router in front of the box. Give every `add-peer` and `remove-peer` the flag `--no-apply`. The
commands that log in to a host (`host-setup`, `up`, `status`, `check`, `down`) do not work for
this gate.

1. Copy the directory `tools/gate/haos` into the box's directory for local apps, as `gate`.
   Install the app "Gate" from the local apps in the app store. The Supervisor builds the image
   on the box: the two tunnel programs from source at the commits `build-binaries.sh` pins. That
   takes a few minutes and needs the Internet.
2. Put the files into the app's configuration directory. That is the directory the Supervisor
   keeps for the app, named after it with `local_` in front. Over SSH, from your machine:

   ```bash
   d="$(mktemp -d)"                       # for you only, and not inside the envs repo
   tools/gate/gate.sh home render --out "$d" --with-secret
   scp "$d"/gate.conf "$d"/gate.nft "$d"/gate.env "$d"/gate-apply <login>@<box>:<that directory>/
   rm -rf "$d"
   ```

3. Start the app. Its log says what it loaded: `up: gate0, 51900/udp, 3 peer(s) with a tunnel,
   rules digest ...`. The digest is the one in the `about` chain that `render` prints.
4. After a change of the peers, do step 2 again. The app looks at the files every few seconds
   and applies them without a restart: `applied: ...` in its log. Peers that stay keep their
   sessions. Files it cannot run a gate from are not applied, and the log says why.

The app refuses to start, with the reason in its log, when a file is missing, when `gate.conf`
has no private key (rendered without `--with-secret`), when there is no TUN device, when the box
does not pass packets on although the peers need it, and when `nft` cannot load the table, for
example on a kernel without nf_tables. It never runs a tunnel without the rules.

What the box and its network need:

- **The router.** When devices or other gates dial this gate, the router needs one forward: the
  gate's UDP port to the box. When this gate only dials another gate (its line for that gate ends
  with where to dial), the router needs nothing: the gate keeps the path open from inside.
- **Docker's firewall.** Docker sets the box's FORWARD chain to drop what no rule accepts, and a
  packet that one firewall drops is dropped whatever another one accepts. So the gate's table is
  not enough to pass a packet from peer to peer, to a machine of the home network or out through
  the exit. The app adds a chain `INFRA-GATE` with two rules, packets that enter and packets that
  leave the tunnel interface, to the kind of iptables that holds Docker's chains, and removes it
  when it stops. Those rules decide nothing: the gate's table still judges every such packet.
- **Rights.** The app shares the box's network and may change it (`NET_ADMIN`). It reads its
  files and cannot write them.

What differs from a gate on a server:

- Nothing compares the box with the files (`check`). The log line and its digest are what you
  have. To remove the gate, stop and uninstall the app and delete the files.
- The private key lies in the app's configuration directory. Whoever administers the box can
  read it, and a backup of the box that includes the app's configuration holds it too.
- A box that runs many apps and integrations is easier to take over than a server that runs
  one thing. Read the paragraph on trust in [Linked gates](#linked-gates) before you link such a
  gate: whoever takes over the box reaches on the other gates what an operator reaches.
- A gate that starts has forgotten its sessions. A peer is back with its next packet; a peer that
  only listens is back when it next sends, at the latest when its keys are renewed after two
  minutes.

## The peer's side on a Linux machine

`tools/gate/peer.sh` sets up the other end on a Linux machine with systemd: a worker node, a
server that must dial one or more gates, or a NAS whose system is a Linux with systemd (Synology
DSM is one). A laptop or a phone uses `client-config` and the AmneziaWG app or `awg-quick`
instead.

```bash
tools/gate/peer.sh worker1 host-setup --env prod --binaries ~/gate-binaries --ssh-host <address>
tools/gate/gate.sh prod add-peer worker1 --role node --public-key <the key host-setup printed>
tools/gate/peer.sh worker1 up --env prod --ssh-host <address>
tools/gate/peer.sh worker1 status --ssh-host <address>
tools/gate/peer.sh worker1 down --confirm worker1 --ssh-host <address>
```

The first argument is the peer's name in `gate/peers`. `--ssh-host` is always needed: the
machine's address is in no environment's files. `--ssh-user` and `--ssh-key` work as in `gate.sh`;
`--ssh-port` is for a machine whose SSH answers on another port.

A login that is not root needs sudo without a password. No shell runs through sudo, so a machine
whose sudo runs programs and refuses shells works too. Each script goes to the machine as a file
that belongs to root, `/usr/local/lib/infra-gate-peer/run`; sudo runs that file, and it is removed
after the run. Sudo must allow `install`, `rm` and that file. With such a login the binaries go as
a tar stream over the SSH connection, not with rsync, so `--binaries` needs `tar` on both sides.

`host-setup` checks the TUN device. When `/dev/net/tun` is missing it loads the `tun` module
(`modprobe tun`, then `insmod /lib/modules/tun.ko`), and makes the device node itself only when
the kernel has the driver and no node appeared. The unit does the same before every start, so the
tunnel comes back after a reboot of a machine that does not load the module by itself. With
`--binaries DIR`, `host-setup` installs the same two programs as on the gate's host; they are
linked statically and need no library of the machine. It makes the machine's private key in `/etc/infra-gate-peer/key`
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
| `/etc/infra-gate-peer/peer.env` | interface, address, MTU, routes, the ports of `--allow-in` |
| `/usr/local/lib/infra-gate-peer/peer-apply` | the helper the unit calls |
| `/etc/systemd/system/infra-gate-peer.service` | the unit |

The interface is `gatep0`; `up --iface` gives it another name, and `up` refuses a name that
another interface on the machine has. It has the peer's address and one
route for every network a gate lets the peer send to. The unit starts before k3s, so a worker
finds the interface when its agent starts. The peer listens on no fixed port. Without `--allow-in`
there is no firewall rule on this side: the gate decides what reaches the peer. When ufw is
active, `up` lets the interface through it, and `down` takes that back. The unit uses only what
systemd 219 knows, so it is the same file on an old system and a new one.

A second `up` changes nothing: no restart, no new handshake. Changed settings are applied to the
running tunnel, and a gate that stays keeps its session. Only a changed unit restarts it, as
another interface name does.

**A filter on the machine: `up --allow-in PORTS`.** For a machine without ufw that should not
rely on the gate alone, such as a backup store that is a `target`. `PORTS` is a list of tcp ports
with commas between them, at most 15. From the tunnel the machine then admits replies to its own
connections, ping and those ports, and drops the rest. What does not come from the tunnel is not
touched.

- The rules are iptables rules in one chain of the tool's own, `INFRA-GATE-PEER`, with one jump to
  it at the top of `INPUT` for the tunnel's interface. No other chain is touched. Both kinds of
  iptables work: the one over nf_tables and the older one.
- The unit's helper makes the rules when the tunnel starts, before the interface has an address,
  and removes them when it stops. When they cannot be made, the tunnel does not come up.
- The option says what holds from now on: an `up` without it removes the filter, and says so.
  Give it on every `up` of such a machine.
- `status` says whether the filter is in place. A program that rewrites `INPUT`, such as the
  firewall page of a NAS, can take the jump away; `status` then says `NOT in place`, and `up` puts
  it back.
- IPv4 only, like the tunnel. Not for a node: flannel needs more than a list of tcp ports.

**After a system update of a NAS.** Whether such an update keeps files in `/etc/systemd/system`
and `/usr/local` was not tried. Run `status` after one. `host-setup` and `up` put back what is
missing; when the key is gone, `host-setup` makes a new one and prints the `add-peer` call for it.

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

`down --confirm <name>` stops the tunnel and removes the unit, the helper, the settings and the
rules of `--allow-in`. The
private key and the binaries stay, so a later `up` needs no new `add-peer`. With `--forget-key`
the key goes too; then take the peer out of every gate with `remove-peer`.

## What the gate does not do

- No access by identity: a peer is a key. Who holds the key is the peer. Keep the list short and
  remove a device the day it is lost.
- No DNS. Peers use addresses, or names you publish yourself.
- No IPv6 in the tunnel.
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
  Then a second gate, linked to the first: what passes between them, the exit, a machine of the
  server's own network, and what a gate without its rules can do to the other.
  Not covered there: systemd itself (a stand-in runs the unit's lines), ufw, and what a device
  does with the exit settings (`awg-quick`, the apps).
- `tests/gate/haos-live.sh` — needs docker: builds the image of the app for Home Assistant OS and
  runs it from rendered files, linked to an ordinary gate. The app joins the network of a
  container that stands for the box, where iptables drops forwarded packets as Docker makes it
  do. It checks what the app refuses to start from, who reaches what through it, that the
  gate's table alone does not get a packet past that drop, that changed files are applied
  while the other peers stay up, and that a stop leaves nothing behind.
  Not covered: a real box, its Supervisor and its kernel.
- `tests/gate/peer-run.sh` (stand-ins) and `tests/gate/peer-live.sh` (docker: two gates, a
  machine that dials both, and a machine like a NAS: a login with sudo that runs no shell, no TUN
  device node, `--allow-in` with both kinds of iptables) — the same two for `tools/gate/peer.sh`.
  Not covered: a real NAS. Loading kernel modules is shown with stand-ins only.
