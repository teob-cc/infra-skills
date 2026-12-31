# KVM guests

A **KVM guest** is a virtual machine on a host of an environment, next to or instead of Kubernetes:
a build box, a demo, a machine that someone else administers with root of their own. The host is
the environment's server or one of its workers; the guest gets an address in a libvirt NAT network
and, when asked for, ports of the host.

`tools/kvm/guest.sh <env> <guest> <command>` creates such a guest from a cloud image and
cloud-init, backs it up while it runs, proves that a backup boots, and builds the guest again from
a backup. What a guest is made of is a small file in the envs repo, so a guest that was lost with
its host can be put back from that file and a backup set.

```bash
tools/kvm/guest.sh prod build1 render       # what would go onto the host; contacts nothing
tools/kvm/guest.sh prod build1 host-setup   # once per host: qemu, libvirt and the tools
tools/kvm/guest.sh prod build1 up
tools/kvm/guest.sh prod build1 status
tools/kvm/guest.sh prod build1 backup --fetch ~/backups/kvm
tools/kvm/guest.sh prod build1 boot-test
tools/kvm/guest.sh prod build1 restore --push ~/backups/kvm/build1/2026-01-01T0000Z
tools/kvm/guest.sh prod build1 down --confirm build1
```

## The guest's files

```
envs/<env>/guests/<guest>/
  guest.properties      # what the guest is made of (below)
  authorized_keys       # public keys of the guest's login, one per line
  user-data.yml         # instead of authorized_keys: a cloud-config of your own, used as it is
```

No secret belongs in these files: public keys only. A `user-data.yml` is committed with the envs
repo and is readable inside the guest, so it must not carry passwords or tokens.

The guest's name is the directory name: lower-case letters, digits and `-`, at most 40 characters.
It is the libvirt name and the host name inside the guest.

### guest.properties

| Key | Default | Meaning |
| --- | --- | --- |
| `KVM_HOST` | the environment's server | a worker of the environment: the name of its directory `envs/<env>/<KVM_HOST>/` |
| `IMAGE_URL` | none | https URL of a cloud image (qcow2 or raw) that runs cloud-init. Without it the guest can only be made by `restore` |
| `IMAGE_CHECKSUM` | none | `sha256:<hex>` or `sha512:<hex>` of the image. Without it the image is used as downloaded, with a warning |
| `OS_VARIANT` | detected | the OS name for virt-install (`osinfo-query os` on the host lists them), e.g. `debian12` |
| `FIRMWARE` | `bios` | `bios` or `uefi` |
| `VCPUS` | `2` | virtual CPUs |
| `MEMORY_MIB` | `2048` | memory in MiB |
| `DISK_GIB` | `20` | size of the disk in GiB; the image is grown to it and cloud-init grows the root filesystem |
| `CPU_MODEL` | `host-passthrough` | the CPU the guest sees. A named model (`EPYC`, `x86-64-v3`) when the guest must be able to move to a host with another CPU |
| `MAC` | derived from `<env>/<guest>` | `52:54:00:xx:xx:xx`, lower case. Set it to keep the MAC of a guest that existed before |
| `IP` | none | fixed address in the libvirt network, outside or inside its DHCP range. Needed for `FORWARDS` |
| `NETWORK` | `default` | the libvirt network |
| `AUTOSTART` | `true` | start the guest when the host boots |
| `LOGIN_USER` | `admin` | the login that `authorized_keys` belongs to (not used with `user-data.yml`) |
| `LOGIN_SUDO` | `true` | that login may become root without a password |
| `INSTANCE_ID` | `<guest>-001` | cloud-init's instance id. Changing it makes cloud-init run its first-boot steps again |
| `FORWARDS` | none | `[bind:]hostport:guestport,...`: ports of the host that lead to the guest |
| `STORAGE_DIR` | `/data/kvm` | where guests' disks live on the host: `<STORAGE_DIR>/<guest>/` |
| `BACKUP_DIR` | `/data/kvm-backup` | where backup sets are written on the host: `<BACKUP_DIR>/<guest>/<set>/` |
| `BOOT_TEST_SECONDS` | `300` | how long `boot-test` waits for a login prompt |

Values come from this file only. A variable of the same name in the operator's shell or in the
host's `env.properties` does not count. Every value is held to the characters it needs before
anything is sent to the host, because the values end up in file names, unit names, XML attributes
and virt-install options there.

The host is reached as `root` at `EXTERNAL_IP` of its `env.properties` (at the address in `VLAN_IP`
when that file has `SSH_VIA=tailscale`); `--ssh-host`, `--ssh-user` and `--ssh-key` override. A
login other than root needs sudo without a password. Everything on the host is done by a script
sent on stdin: the ssh command line is `bash -s` and nothing else.

## Why a guest looks like this

| Choice | Reason |
| --- | --- |
| The disk is a full copy of the image, not an overlay on it | One file is the whole guest. A backup, a move or a restore needs no second file that must be found again and must not have changed. |
| The cloud-init seed is a read-only virtio disk, not a CD-ROM | The `genericcloud` kernels of Debian have no SATA driver. A seed on a CD-ROM is invisible to them: cloud-init does nothing, the guest gets no login and, on these images, no network. A virtio disk is seen by every image that boots from one. |
| The address is a reservation in the libvirt network | A forward points at an address. Without a reservation the address is whatever lease dnsmasq hands out, and the forward breaks when it changes. `up` refuses an address that is reserved for or leased to another guest. |
| A forward is a systemd unit running `socat` | It survives a reboot of the host, it is visible in `systemctl`, and its whole definition is one line. It works whatever the host's firewall tool is. |
| No password anywhere | The login's password is locked and SSH takes keys only. With `LOGIN_SUDO=true` the login gets a sudo rule without a password, because a locked password cannot answer sudo's prompt. |
| Directories and files that the script makes are closed to other users | A disk or a backup holds everything the guest holds. A directory that exists already keeps its owner and mode. |

A forward listens on the host; it does not open the host's firewall. Where a firewall is on (ufw on
the hosts this repository provisions), a port that must be reachable from outside has to be allowed
there as well, and that is a decision of its own. Bind a forward to one address to keep it off the
others: `127.0.0.1:2222:22` is reachable through an SSH tunnel only.

## Commands

**`render`** prints the cloud-init files, the address, the virt-install call and the forward units.
It contacts nothing; use it to review a new `guest.properties`.

**`host-setup`** installs qemu, libvirt, virt-install, cloud-image-utils, socat and zstd with
apt-get, starts the libvirt network and checks that `/dev/kvm` is there.

**`up`** creates the guest when it is not there: it downloads the image once per host
(`<STORAGE_DIR>/_images/`), checks it, builds the disk and the seed, defines and starts the guest.
A guest that exists keeps its disk and its definition: `up` never rebuilds one. In both cases it
then makes the address reservation, the autostart setting and the forwards match the file. Forward
units of the guest that are no longer in `FORWARDS` are removed. Changing `VCPUS`, `MEMORY_MIB` or
`DISK_GIB` of a guest that exists has no effect; change those with virsh, or make the guest again
with `down` and `restore`.

**`status`** shows the state, the address the guest holds against the one configured, the disk,
whether the guest agent answers, the forwards and the backup sets.

**`backup`** writes a backup set and prints its path. With `--fetch DIR` it then copies the set to
`DIR/<guest>/<set>` on the machine the script runs on and compares the checksums there. A copy
that stays on the host is lost with the host.

**`boot-test`** starts a set (the newest, or `--set NAME`) in a throwaway guest with the memory and
CPU of the config, **without a network**, and waits for a login prompt on its serial console. The
copy of a running service must not answer for the original, call out, or take its address. The
guest writes to an overlay that is deleted afterwards; the set is not written to.

**`restore`** builds the guest from a set (the newest, `--set NAME`, or `--push DIR` to copy a set
from this machine to the host first). It refuses when the guest or its disk exists: remove the
guest with `down` and move the disk away, so that nothing is overwritten by a restore. The seed of
the set is used again, so cloud-init finds the instance it knows and does not run its first-boot
steps a second time; `--fresh-seed` builds the seed from the config instead, with the keys that are
in it now.

**`down --confirm <guest>`** shuts the guest down, removes its definition, its forwards and its
address reservation. The disk and the backup sets stay. `--force` powers the guest off when it has
not shut down after two minutes.

## Backup sets

```
<BACKUP_DIR>/<guest>/<UTC time, e.g. 2026-01-01T0000Z>/
  disk.qcow2        # the whole disk in one file, no backing file, zstd-compressed
  backup.xml        # what libvirt was asked for (a running guest only)
  MANIFEST.txt      # guest, time, how consistent the copy is, host and hypervisor versions
  SHA256SUMS        # of every file in the set; written last, so a set without it is unfinished
  host/
    domain.xml              # the guest's libvirt definition
    network-<network>.xml   # the libvirt network with its reservations
    disk-chain.txt          # the disk and its backing files as they were
    seed.img, meta-data.yml, user-data.yml
    *.service               # forward units, and any unit on the host that carries the guest's name
```

**A running guest** is copied in libvirt's pull mode: qemu serves the disk as it is at one moment
over a socket and keeps the blocks that the guest overwrites meanwhile in a scratch file. The copy
is read from the socket straight into the compressed file, so the host needs room for the
compressed copy only; the script checks the free space first. The guest keeps running and is not
paused.

How consistent that moment is depends on the guest:

| In the guest | The copy is | `MANIFEST.txt` says |
| --- | --- | --- |
| `qemu-guest-agent` runs | taken with the filesystems frozen for the moment the copy starts | `filesystems frozen through the guest agent` |
| no agent | what the disk held at that moment, as after a power cut | `point in time, as after a power cut` |

A journaling filesystem and a database with a write-ahead log come back from the second kind as
they do from a power cut. Whether they do is what `boot-test` shows for the system, and only a look
inside the restored guest shows it for the data. Install `qemu-guest-agent` in a guest whose data
matters, or stop the guest for the backup.

**A guest that is shut off** is copied from its disk file.

The script handles a guest with exactly one writable disk and refuses others.

A set is self-contained: `restore` needs the set and the guest's files in the envs repo, nothing
else from the old host.

### AppArmor

libvirt confines each guest's qemu by an AppArmor profile and extends that profile for the scratch
file of a backup. On a host where `security_driver` was set to `"none"` in `/etc/libvirt/qemu.conf`
*after* a guest started, that guest's qemu is still confined but libvirt no longer extends its
profile, and the backup is refused with "Permission denied". The script then adds the one scratch
file to the profile the way libvirt would (`virt-aa-helper`) and puts the profile's file list back
when the backup ends. It says so when it does.

## Rebuilding a guest on another host

1. Keep `envs/<env>/guests/<guest>/` in the envs repo and a backup set off the host
   (`backup --fetch`, then wherever your backups go).
2. On the new host: `host-setup`, then `restore --push <the set>`.
3. `status`, and log in through a forward.

A guest whose disk did not start from a cloud image (it was installed by hand, or copied from
another machine) has no `IMAGE_URL`; steps 1 to 3 are the only way to make it, so its backup set is
the guest. To record such a guest, write its `guest.properties` with the `MAC`, `IP`, `CPU_MODEL`,
sizes and `INSTANCE_ID` it has now, and put the user-data of its seed next to it as
`user-data.yml`.

## Checks

`tests/kvm-guest/run.sh` runs the script against stand-ins for ssh, rsync and virsh: what `render`
prints, which values are refused, what reaches the host and how, and the parts of the host script
that decide about addresses and backup sets. It contacts no host.
