---
name: provision
description: Provision or reprovision a K3s platform environment from scratch on Hetzner bare-metal or Cloud VMs. Use when the user asks about provisioning, reprovisioning, setting up, destroying, or rebuilding an environment.
argument-hint: "[env-name]"
---

# Provisioning Skill

When the user asks to provision or reprovision an environment, follow this sequence. If no
environment name is given, list the directories under the envs root (see CLAUDE.md for how it is
resolved) and ask which one. If the environment config doesn't exist yet, run `/new-env` first.

Throughout this document `<HOSTNAME>` means the base domain from the environment's
`env.properties` — every service host is `<service>.<HOSTNAME>`.

## Before You Start

1. Read `envs/<env>/env.properties` for HOSTNAME, EXTERNAL_IP, VLAN_IP, ACME_EMAIL and
   `UP_OPTIONAL_STEPS` (which optional components this environment runs). If the environment
   has its own `CLAUDE.md`, read it now — its **Post-provision checklist** section (if any) is
   part of the job, see Step 12.
2. Verify prerequisites exist:
   - `envs/<env>/secrets.plain/github-oauth-credentials.yaml` — GitHub OAuth App credentials
     (callback URL `https://dex.<HOSTNAME>/callback`)
   - `envs/shared/secrets.plain/cloudflare.yaml` — Cloudflare API token (DNS)
   - `envs/shared/secrets.plain/github-app-credentials.yaml` — GitHub App for CI runners
   - `envs/shared/secrets.plain/tailscale-api-key.txt` — Tailscale API key (node auth keys are
     minted from it; an expired key stalls the server step after the wipe)
   - SSH key at `~/.ssh/id_ed25519`; SOPS age key at `~/.config/sops/age/keys.txt`
   - Tools: kubectl, helm, sops, age, yq, jq, curl, openssl
   - If any secret file is missing, `/new-env` documents its shape and how to create it.
3. `tools/preflight-local.sh` checks the local toolchain in one go; `tools/validate-keys.sh <env>`
   validates every credential **before** anything destructive runs — always run it ahead of a
   `--wipe`, and do not proceed with a FAIL.
4. `secrets.sops/` is the source of truth; `secrets.plain/` is a working copy that drifts.
   `tools/sops/apply.sh --dry-run <env>` (and `shared`) must print **no WARNING lines** before a
   reprovision — a WARNING means a never-encrypted file or a plaintext value that differs.
   Refresh the working copy with `tools/sops/decrypt.sh --force <env>`.
5. **Reprovisioning an existing environment:** before `--wipe`, list what the server holds that
   exists nowhere else — Nexus hosted repositories (private artifacts), Harbor images, PVC data,
   CI runners other repos depend on — and confirm each is migrated, mirrored, or explicitly
   wipeable. "The app moved" does not mean "its build inputs moved".

## Provisioning Sequence

All commands run from the `infra-skills/` directory. Run them **in order** — each step depends on
the previous ones. Always confirm with the user before executing destructive or remote commands.

> **Orchestrated alternative:** `tools/up.sh <env>` runs Steps 2–9 in order (including the
> runner-image step and a final observability re-apply after kafka/scylla), resumable — it
> starts with `tools/preflight-cluster.sh <env>` (read-only: node, DNS, 443, pod MTU vs runner
> dockerMTU, Tailscale freshness) and retries a transient step failure once. It
> records completed steps under `~/.local/state/infra-skills/` and continues from the first
> incomplete one on re-run. Optional steps run when the environment lists them in
> `UP_OPTIONAL_STEPS` (or with `--with-optional`). Use the per-script path below when you need to
> explain, customise, or debug a step; use `up.sh` for a straight run. Either way, finish with
> `tools/doctor.sh <env>` — a read-only health and drift check over the whole environment.

### Step 1 — Server Provisioning

Choose based on `env.properties`: if it has `HCLOUD_SERVER_TYPE`, it's a **Cloud** environment;
otherwise **bare-metal**.

#### Option A: Bare-Metal Server
Wipes the server, installs Ubuntu 24.04, sets up LVM-on-RAID1, installs K3s + Tailscale,
configures UFW (only 443/tcp from the Internet).
```bash
tools/provision-hetzner-baremetal.sh <env> --wipe
```
`BASE_OS_IMAGE` in env.properties picks the Hetzner image (default `Ubuntu-2404-noble`; e.g.
`Ubuntu-2604-resolute` for 26.04 LTS — the postinstall follows the installed release). For an
environment that will be wiped and rebuilt often, set `ACME_STAGING=true` so certificate
re-issuance does not hit Let's Encrypt's duplicate limit (5 per week per name set).

**WARNING:** `--wipe` is destructive — it reinstalls the OS. `tools/validate-keys.sh` prints the
server's Robot name, product and datacenter: read them back to the user and get an explicit yes
before running. A server whose Robot name is another environment's hostname is a red flag, not
a formality.

#### Option B: Hetzner Cloud VM
Creates a Cloud VM via the Hetzner Cloud API, attaches it to a Cloud Network, sets up Tailscale
for admin SSH, and runs postinstall (K3s, UFW, etc.).
```bash
tools/provision-hetzner-cloud.sh <env>                      # Full lifecycle: create + provision
tools/provision-hetzner-cloud.sh <env> --create-server      # Create server only
tools/provision-hetzner-cloud.sh <env> --provision-only     # Provision existing server
tools/provision-hetzner-cloud.sh <env> --destroy            # Tear down (server + Tailscale + DNS)
```
Requires `envs/shared/secrets.plain/hetzner-cloud-token.txt`. **`--destroy`** removes the server,
the Tailscale device, and the Cloudflare DNS records — confirm with the user first.
`--dry-run` prints every API call (bodies with user data redacted) and changes nothing; run it
first. Before creating, the script checks that `HCLOUD_SERVER_TYPE` is available in
`HCLOUD_LOCATION` and lists the alternatives when it is not (Hetzner's CX types are often out of stock).

#### Tenant worker on Hetzner Cloud (a node for another organisation's pods)
A VM in **your own** (the operating org's) Hetzner project, with the shared ops token, that runs
only one tenant's pods and joins this cluster over Tailscale as an isolated tenant worker, through
`join-worker.sh --tenant` (docs/TENANTS.md). You hold root and every key; the tenant gets pods,
never a shell. The script refuses to create the node until the tailnet policy confines
`tag:tenant-<tenant>` to the cluster server's tcp:6443 and udp:8472.
Config in `envs/<env>/<tenant>-<n>/env.properties`; details in docs/HETZNER-CLOUD-TENANT.md.
```bash
tools/provision-hetzner-cloud.sh <env> --worker <tenant>-1 --dry-run   # the plan; nothing changes
tools/provision-hetzner-cloud.sh <env> --worker <tenant>-1             # create, provision, join
tools/provision-hetzner-cloud.sh <env> --worker <tenant>-1 --destroy   # remove from cluster, delete
```
Creates billable resources and joins a node to a live cluster: get the user's go first.

#### Entity scope (worker group with its own Kafka and Scylla)
A group of Hetzner Cloud workers, labelled and tainted `infra-skills/scope=<scope>`, that runs only its
own Kafka, Scylla and the apps that join it. Not part of provisioning an environment: the `/scope`
skill and `tools/k3s/scope.sh <env> <scope> up|status|measure|down` (docs/SCOPES.md).

#### k3s server defaults
Both options write these on a new server before k3s first starts; `tools/doctor.sh` (check
`k3s-server`) warns where they are missing:
- **Secrets encrypted at rest** (`secrets-encryption: true` in `/etc/rancher/k3s/config.yaml`). The
  key lives in `/var/lib/rancher/k3s/server/cred/encryption-config.json`; `tools/backup.sh` copies it
  with the datastore, because a datastore restore without it cannot read a single Secret. On the
  node: `k3s secrets-encrypt status`. A running cluster is **not** switched over by the
  provisioners. That takes k3s v1.33.10 / v1.34.6 / v1.35.3 or later and a window after a fresh
  state backup: `k3s secrets-encrypt enable`, add `secrets-encryption: true` to the config and
  restart k3s, `k3s secrets-encrypt rotate-keys` (re-encrypts every Secret), restart again, then
  `status` must say `Enabled` / `reencrypt_finished`. Back up `server/cred/` again afterwards.
- **Traefik edge** (`/var/lib/rancher/k3s/server/manifests/traefik-config.yaml`, a HelmChartConfig
  rendered by `provision::k3s_traefik_config`): port 80 answers with a 301 to HTTPS, every HTTPS
  response carries `Strict-Transport-Security` (Middleware `kube-system/hsts`, no
  `includeSubDomains`, no preload), and the Service keeps `externalTrafficPolicy: Local`. It uses
  static Traefik flags, so it holds across the chart's 38 -> 39 key rename. The redirect is safe
  for certificates because identity.sh's ClusterIssuer solves DNS-01; an HTTP-01 issuer would
  break. Knobs in env.properties: `TRAEFIK_HTTPS_REDIRECT` (default `true`) and
  `TRAEFIK_HSTS_MAX_AGE` (default `300`, `0` = no HSTS). **Raise max-age in steps** once every
  host has served HTTPS cleanly for a while: 86400 after about a week, then 31536000. A browser
  that has seen the header refuses plain HTTP for that long, so a high value cannot be taken
  back quickly. On a running server, raise it by rewriting the file (k3s applies the change; a
  `kubectl edit` is undone at the next k3s start):
  ```bash
  TRAEFIK_HSTS_MAX_AGE=86400 bash -c 'source tools/provision-common.sh; provision::k3s_traefik_config' \
    | ssh root@<server> 'umask 077; cat > /var/lib/rancher/k3s/server/manifests/traefik-config.yaml'
  ```
  Set the same value in env.properties, so a reprovision keeps it.
  `TRAEFIK_IMAGE_TAG` (default empty = the Traefik k3s bundles) runs an upstream
  `docker.io/traefik` patch release over the bundled chart, e.g.
  `v3.7.22@sha256:<index digest>`, when Traefik fixes an advisory before k3s bundles the fix.
  Only a patch of the bundled minor; remove it once k3s bundles that version or newer. It goes
  live the same way: rewrite the file on the server (k3s rolls the Traefik Deployment).

#### Tailnet tag
`TAILSCALE_TAG` in env.properties (one tag, e.g. `tag:env-prod`) is the device's tailnet tag. Every
provisioner that runs `tailscale up` (bare-metal and Cloud servers and private workers,
`provision-gpu-host.sh` from the worker directory's own file, tenant workers) mints the auth key
with it and passes `--advertise-tags` with it, so a re-provision brings the device back tagged.
Tenant workers default to `tag:tenant-<tenant>`. A device without its tag is user-owned
(`autogroup:member`: on a tailnet segmented by tags that usually reaches everything, and its node
key expires). The tag is read from the node's own env.properties only; a `TAILSCALE_TAG` exported
in your shell is ignored. Unset keeps the old behaviour, untagged, with a warning. These stop the
script before any API call: a malformed value, a tenant tag (`tag:tenant-*`) on a server or a cluster
worker, and any tag but `tag:tenant-<tenant>` on a tenant worker. The tag must be in `tagOwners` of
the tailnet policy, owned by the Tailscale API key's user (or that user is an admin). If the tagged
key is refused, the run stops: there is no untagged fallback. The provisioners and `doctor.sh` keep
the API key and the auth keys out of `bash -x` traces and `--debug` logs, and off curl's command line.
`tools/doctor.sh` (check `tailnet-tags`) warns when the server's or a worker's device is untagged
or carries another tag. A provisioner never retags a device that is already logged in (it warns
instead): retag it in the admin console (Edit ACL tags). By hand, `tailscale up` needs every
non-default flag again, `--advertise-tags=<tag>` included. Test without a tailnet:
`tests/tailscale-tag/run.sh` (stubs for curl, ssh and the Tailscale CLI).

#### Host defaults: firewall and sshd
Every postinstall sets these on a new host:
- **UFW** denies incoming traffic except over Tailscale and the private networks, and 443/tcp. The
  bare-metal script also opens 80/udp, because the VPN gateway can listen there (`AWG_HOST_PORT=80`).
  Two more ports are opt-in in env.properties, `true` or `false`, off by default:
  `UFW_ALLOW_MINECRAFT` (25565/tcp) and `UFW_ALLOW_WG1` (81/udp, a second WireGuard interface).
  UFW filters what a process on the host listens to. A NodePort or hostPort is forwarded to a pod
  and passes it by, so do not read a missing UFW rule as "this port is closed".
- **NodePorts** 30000-32767 (TCP, UDP, SCTP) are closed on the public interfaces, by an nftables table and a
  systemd unit of their own, `infra-nodeport-guard`. This happens before Tailscale and k3s are installed, and
  the postinstall stops there when it fails: no completion marker, no reboot, SSH open as before, and the
  provisioner exits 1. Fix the cause it names and run the provisioner again, without `--wipe` and
  `--confirm-server-name`: `--wipe` reinstalls the server and erases it. k3s starts only while the
  guard's check passes, at every boot and every restart ("When the NodePort guard fails" below). Public interfaces are
  those with a default route and a public address. When that is ambiguous (a default route on an interface with only private
  addresses behind NAT, for one) it refuses; name them then in env.properties: `PUBLIC_INTERFACES="eth0 eth1"`.
- **sshd** takes keys only: `PasswordAuthentication`, `KbdInteractiveAuthentication` (the other way
  to type a password) and `X11Forwarding` are off, in `/etc/ssh/sshd_config.d/00-infra-hardening.conf`.
  sshd keeps the first value it reads, so the file must sort before what the image ships. It is
  written only once `admin` has a key that sshd accepts, and loaded only when `sshd -t` passes and
  `sshd -T` shows the values in effect; otherwise the postinstall prints a WARNING and sshd stays as it was.

`provision-gpu-host.sh` (a GPU box, often on a LAN) sets the same sshd defaults, for the user it logs
in as, and a firewall of its own: SSH over Tailscale only. A new host has 22/tcp open on every
interface until the script has logged in over Tailscale from your machine; it then deletes that rule.
Without that login the rule stays, and the script prints how to close it. It also stays when a deny or
reject rule in front of the `tailscale0` rule can block SSH there (UFW applies the first match): the
script names that rule. When UFW is off and a saved deny or reject could block the login in use, the
script changes no rule, leaves UFW off and stops with the name of the rule; delete it, then re-run.
The rules are all about port 22: when your login reaches the host on another port, or the script cannot
tell on which one, it stops before any rule is changed (`--skip-ufw` leaves the firewall to you).
SSH is reported closed only when no other allow or limit rule could admit 22/tcp; the rules that may
(for another interface, a source, an application profile) are named and stay. `UFW_ALLOW_SSH_FROM` in
the worker's env.properties keeps SSH open to more networks, e.g. the LAN (`192.0.2.0/24`, several
separated by spaces or commas). A re-run uses `VLAN_IP` when `EXTERNAL_IP` no longer answers; it never
removes a network you take out of `UFW_ALLOW_SSH_FROM`: it names that rule, delete it on the host.
Test without a host: `tests/gpu-host/run.sh`.

#### Kubernetes API audit log
Off by default. `K3S_AUDIT_LOG=true` in env.properties makes a new server record who changed what
through the API, who read a Secret, and who opened a shell or a tunnel into a pod. Only metadata:
request and response bodies are never recorded, so no Secret, ConfigMap or token content gets into
the log. One exception to know: the command line of a `kubectl exec` is part of its URL, so a password
typed there does end up in it. Other reads, leases, events and the status updates of the control plane
are left out. The log is `/var/lib/rancher/k3s/server/logs/audit.log`, readable by root only, at most
100 MB per file and 9 rotated files (**about 1 GB**), no older than 30 days. Loki does not collect it.

The API server does not start with a policy it cannot parse. The postinstall therefore takes the
setting out again when the API does not come up, and prints an ERROR; `doctor.sh` (check
`k3s-server`) warns while `K3S_AUDIT_LOG=true` and the API server runs without the log.

To turn it on for a running server, take a window: k3s restarts and the API is away for a minute or
two, while running pods carry on. Set `K3S_AUDIT_LOG=true` in env.properties, then:
```bash
bash -c 'source tools/provision-common.sh; provision::k3s_audit_files_script' | ssh admin@<server> sudo bash -s
ssh admin@<server> 'sudo timeout 300 systemctl restart k3s; sudo k3s kubectl get --raw /readyz; echo; sudo ls -l /var/lib/rancher/k3s/server/logs'
```
`/readyz` must answer `ok` and `audit.log` must be there (right after the restart it can take a
minute). If not, this turns it off again, and `journalctl -u k3s | grep -i audit` says why:
```bash
ssh admin@<server> 'sudo rm /etc/rancher/k3s/config.yaml.d/20-infra-audit.yaml; sudo timeout 300 systemctl restart k3s'
```

#### Bring an existing host to the defaults
A postinstall runs once per host, so a host that is already running keeps the rules and the sshd
settings it was born with. `tools/doctor.sh` (checks `host:server`, `host:<worker>`) looks over SSH
for the two firewall rules without their switch, and for a pending reboot. Each step is safe to repeat:
1. **Firewall.** See whether anything uses the ports, then delete the rules. A rule that is already
   gone gives "Could not delete non-existent rule", which is fine.
   ```bash
   ssh admin@<host> "sudo ss -lntup | grep -E ':(25565|81) '; sudo ufw status numbered"
   ssh admin@<host> 'sudo ufw delete allow 25565/tcp; sudo ufw delete allow 81/udp'
   ```
   Undo: `sudo ufw allow 25565/tcp comment minecraft`, `sudo ufw allow 81/udp comment wireguard-wg1`.
2. **sshd.** Keep one SSH session open until a second, new one has worked.
   ```bash
   bash -c 'source tools/provision-common.sh; provision::sshd_hardening_script admin' | ssh admin@<host> sudo bash -s
   ssh -o ControlPath=none admin@<host> true && echo "key login works"
   ssh -o ControlPath=none -o PubkeyAuthentication=no -o BatchMode=yes admin@<host> true   # must say: Permission denied (publickey)
   ```
   The argument is the user whose key is checked first. The script changes nothing and exits 1 when
   that key would not work. Undo: remove `/etc/ssh/sshd_config.d/00-infra-hardening.conf` and
   `sudo systemctl reload ssh`. Over Tailscale SSH the last command proves nothing, because that
   does not go through sshd: use `sudo sshd -T | grep -iE 'passwordauth|kbdinteractive|x11forwarding'`.
3. **NodePorts.** Every Service of type NodePort or LoadBalancer answers on the public address whatever
   `ufw status` says: Kubernetes redirects the port before UFW sees the packet. This closes 30000-32767
   (TCP, UDP, SCTP) on every interface with a default route and a public address; Tailscale, VLAN and private
   networks keep them, and ingress on 443 is not affected. A pod's `hostPort` outside that range is still public.
   ```bash
   guard=$(bash -c 'source tools/provision-common.sh; provision::nodeport_guard_script') && ssh admin@<host> sudo bash -s <<<"$guard"
   ssh admin@<host> sudo /usr/local/sbin/infra-nodeport-guard-check   # what is really loaded, against the interfaces of now
   ssh admin@<host> sudo nft list table inet infra_nodeports          # the counter shows what was dropped
   ```
   The first line sends the script only when all of it is there. The script says what it changed when it stops. It
   writes no file and no rule when it cannot tell which interfaces are public; name them then:
   `provision::nodeport_guard_script "eth0 eth1"`. Running it again replaces the rules in one step. A running k3s is
   not touched, but from now on it starts only while the check passes. Do not enable Ubuntu's `nftables.service`:
   its default configuration flushes the rules of k3s and UFW.

   Undo, all of it:
   ```bash
   sudo rm /etc/systemd/system/k3s.service.d/infra-nodeport-guard.conf /etc/systemd/system/k3s-agent.service.d/infra-nodeport-guard.conf
   sudo systemctl disable --now infra-nodeport-guard
   sudo rm /etc/systemd/system/infra-nodeport-guard.service /etc/infra-nodeport-guard.nft /usr/local/sbin/infra-nodeport-guard-check
   sudo systemctl daemon-reload
   sudo nft delete table inet infra_nodeports
   ```
   Stopping or disabling the unit alone does not open the ports. While the unit's file is there, the
   provisioners take the server for one whose guard fails, not for one from before the guard: they stop with
   an error instead of a warning. On a server that was set up with the guard that stays so after the undo.
4. **Reboot**, if doctor says one is pending: in a window, one host at a time.

#### When the NodePort guard fails

One check decides: `sudo /usr/local/sbin/infra-nodeport-guard-check` passes only when the loaded rules close the range
on every public interface the host has now, and it says what is wrong otherwise. When it fails at boot, k3s (server or
agent) stays down; SSH, Tailscale and the network do not wait for it. systemd tries k3s again every 5 seconds, so k3s
comes up by itself after the repair:

- the rules are gone or changed: `sudo systemctl reload-or-restart infra-nodeport-guard`. It loads
  `/etc/infra-nodeport-guard.nft` only when none are loaded or the loaded ones are wrong, and then checks again; rules
  that pass stay as they are, and so do rules that cannot be judged because something could not be read. A plain
  `systemctl start` does nothing while the unit counts as active;
- the check passes, but a provisioner says that the guard does not hold: the unit is disabled, so the rules would not
  come back after a reboot. `systemctl is-enabled infra-nodeport-guard` says so, and
  `sudo systemctl enable infra-nodeport-guard` repairs it;
- the interfaces changed (another uplink, IPv6 on a second one): install the guard again as in step 3 above, with the
  names in `PUBLIC_INTERFACES` when env.properties has them;
- then run the check again.

A k3s that runs already is never stopped by the guard. Not covered: interfaces that change between two checks. Nothing
watches them; the next start of k3s, run of the provisioner or run of the check finds it, so run the check after a change
to the network. A public address on an interface without a default route has to be named in `PUBLIC_INTERFACES`. When k3s
is restarted and held back, the pods and port redirects of the earlier k3s stay until a reboot or `k3s-killall.sh`.

The provisioners ask the server the same question over SSH at the end of every run, on a finished server too. So a
finished server that does not answer over SSH, or whose admin login fails, now ends the run with exit 1, also when root
still answers: without admin no worker is joined and no kubeconfig is fetched, and the last lines say which. A kubeconfig
that cannot be read there or written here ends it with exit 1 too. After a reboot they ask for up to 3 minutes, because
SSH answers before the guard's unit has run. On Hetzner Cloud a rerun finds a finished server over Tailscale, also with
public SSH closed; it takes a device of that name only when the instance id on the host is the server's id.

A rerun on an unfinished server asks that server for its own Tailscale address. When it has one, no device is deleted:
the run names the other devices with the same name, and you remove those of servers that are gone in the Tailscale admin
console. When the server cannot tell, or the tailnet does not know its device, the run stops, says what to do, and deletes
nothing. On bare metal a server is looked up by its name only while one device has that name.

A server that is not logged in, a new one too, needs its name for itself. The run deletes the devices with that name that
are not connected: earlier servers left them. A connected one can be a server that is running, and behind its firewall
that server can be reached over Tailscale only. So the run asks for up to 2 minutes, because a server that was wiped or
logged out just now can still be shown as connected, and then stops with exit 1: it deletes no device at all and does
not start the postinstall. It names each such device (id and addresses). Then:

- It is a running server: give one of the two another name. On the running one: `sudo tailscale set --hostname=<another
  name>`; or for the new one another `HOSTNAME` in its `env.properties`.
- Its server is gone, or it is an earlier login of the server that you are setting up: remove the device in the Tailscale
  admin console.
- Then run the provisioner again, without `--wipe` and `--confirm-server-name`.

The run stops in the same way when the list of devices cannot be read, or when a device of an earlier server cannot be
deleted. Without a readable Tailscale API token a bare-metal run stops before it starts, and so does the setup of a cloud
server with a `TAILSCALE_TAG`. Only a cloud setup without a tag, or one with `--skip-tailscale`, goes on without the
token: it neither lists nor deletes devices, and takes no device with that name for this server.

Tests: `tests/host-hardening/run.sh` (no server needed) and `tests/host-hardening/live.sh` (the guard with a real nft and
systemd, in a Docker container without network).

Both options write `envs/<env>/kubeconfig.yaml` with the Tailscale IP as the API server address,
and save an encrypted copy to `envs/<env>/secrets.sops/kubeconfig` (commit it). The plaintext
file is gitignored; in a fresh clone run `tools/sops/kubeconfig.sh restore <env>`.

#### Firewall off
UFW lets SSH in only over Tailscale and the private network, so the postinstall leaves it off on a server that is not in
the tailnet, on one that was in it before the run when your computer cannot log in there, and on one that had lost its
login and was logged in anew. The server remembers such a new login: the postinstall switches the firewall on only in a
later run of the provisioner that could log in over Tailscale, not when you start `/root/postinstall.sh` by hand. No run
switches it on once the postinstall has completed: do that by hand, with the steps below.

While it is off, a run ends with "NOT FINISHED: the firewall (UFW) ... is OFF" from the moment that it starts the
postinstall, or finds that an earlier run completed it: also with `--skip-tailscale`, when a later step or the check of
the NodePort guard fails, and after Ctrl-C. It ends with "NOT CHECKED: ..." when `admin` cannot log in (on a new
bare-metal server the postinstall creates that user; a cloud server has it from cloud-init), the server does not answer,
or its answer says neither "inactive" nor, without an error, "active". A run that did not see that the postinstall is
complete says "Do not switch it on by hand now": the rules that
let you in may be missing. Run the provisioner again first, without `--wipe` and `--confirm-server-name`; after Ctrl-C the
postinstall can still be running on the server, so give it some minutes.

Near its end the postinstall switches root login off. A cloud server whose postinstall stopped after that cannot be
continued by the provisioner, which logs in as root there. Log in as `admin` and run on the server:
`sudo bash /root/postinstall.sh` (bare metal set up as `admin`: `/tmp/postinstall.sh`). It continues at the step that
failed and reboots the server when it completes. It can switch the firewall on, or leave it off. Then run the provisioner
again for the steps after the postinstall.

Until the firewall is on, SSH, the Kubernetes API and whatever else listens on the host can be reached from the
Internet. Once the postinstall is complete:

1. On the server, unless `tailscale status` shows that it is logged in, with the values from `env.properties`:
   `sudo tailscale up --ssh --hostname <HOSTNAME> --accept-routes --advertise-tags=<TAILSCALE_TAG>`
   (without `--advertise-tags` when `TAILSCALE_TAG` is not set).
2. From your computer, check the login over Tailscale: `ssh admin@<Tailscale address>`. Do not go on without it.
3. On the server: `sudo ufw --force enable && sudo systemctl enable ufw`.
4. Only on a server with the control plane, not on a worker: `kubectl` now needs the Tailscale address. On the server, add
   it under `tls-san:` in `/etc/rancher/k3s/config.yaml` and run `sudo systemctl restart k3s`. Then run the provisioner
   again: it writes a kubeconfig with that address.

Public SSH is closed now, so the next run finds the server over Tailscale only: run it without `--wipe`,
`--confirm-server-name` and `--skip-tailscale`, and with a readable Tailscale API token
(`envs/shared/secrets.plain/tailscale-api-key.txt`).

#### Worker nodes (optional)
An environment may have worker directories `envs/<env>/<worker>/env.properties` with
`MASTER_VLAN_IP` / `MASTER_HOSTNAME` (and `NODE_LABELS`, `NODE_TAINTS`, `REGISTRY_HOSTS` for
special nodes such as a GPU box, and its own `TAILSCALE_TAG`). A node that is powered on only when needed gets
`infra-skills/on-demand=true` in `NODE_LABELS`, so the alert rules treat it as parked rather
than failed while it is off (docs/ALERTING.md, "On-demand nodes"). Join them after the master
is up — and again after any reprovision, since the cluster CA and node token are new:
```bash
tools/k3s/join-worker.sh <env> <worker>
```

### Step 2 — Identity (cert-manager + Dex + Pomerium)
Must run first among the K3s scripts — cert-manager and Dex are dependencies for everything else.
```bash
tools/k3s/identity.sh <env>
```
Provisions cert-manager for TLS, the Dex OIDC provider with GitHub OAuth, and the Pomerium auth
proxy with routes from `pomerium-routes.yaml`. Later route changes: edit that file and run
`tools/k3s/apply-pomerium-routes.sh <env>`, which also brings Pomerium to the bundled chart's image
and refuses to drop live routes missing from the file (`--allow-route-removal` when deliberate).

### Step 3 — Environment secrets
Applications synced by ArgoCD (Step 6) reference the Secrets committed in `envs/<env>/secrets.sops/`;
without them their pods never start. Apply the committed set now (missing namespaces are
created; Helm and ArgoCD adopt them later):
```bash
tools/sops/apply.sh <env>          # decrypts secrets.sops and applies it to the current context
```
Verify the kubectl context first — `apply.sh` targets whatever context is current. Use
`--dry-run` to preview; `--plain` only for a secret you just wrote and have not encrypted yet.

### Step 4 — Harbor (container registry)
Must run before the GitHub Actions runners, since runners push images to Harbor.
```bash
tools/k3s/harbor.sh <env>
```
Harbor with Dex SSO and a Docker Hub proxy cache, at `harbor.<HOSTNAME>`. Creates a robot account
for CI/CD. After a reprovision Harbor is **empty**: every application image must be rebuilt by
its repository's CI (Step 10) before ArgoCD can start it.

`library` and `dockerhub-proxy` end up **private**. Before that the script creates the pull-only
`robot$node-pull` (Secret `harbor/harbor-node-pull`, encrypted into `secrets.sops/` - commit it),
writes it into the server's `/etc/rancher/k3s/registries.yaml` over SSH (root at `TAILSCALE_IP`
or `EXTERNAL_IP`; override with `NODE_SSH_USER` / `NODE_SSH_HOST`) and **restarts k3s** when that
file changed - the API is away for up to a minute. With agent nodes, or with `--skip-node-auth`,
the script **fails** (projects not made private) until each agent has been (re)joined with
`join-worker.sh` and the script is re-run with `HARBOR_PRIVATE_PROJECTS=force`. Privacy is a
postcondition: the run exits non-zero unless anonymous pulls get 401 and the pull robot gets in.
On an installed Harbor, `harbor.sh <env> --privacy-only` does just this step (no Helm upgrade,
so no accidental downgrade when the cluster runs ahead of the pins); `doctor.sh` reports a public
project as CRIT (`harbor-privacy`). Pins: `HARBOR_CHART_VERSION`,
`HARBOR_IMAGE_TAG` (docs/GITOPS.md).

People log in with SSO, CI and the nodes with robot accounts. The local `admin` account is only
the script's API bootstrap: its random password is generated at first install and lives only in
the cluster (`harbor/harbor-core`, key `HARBOR_ADMIN_PASSWORD`), never in env.properties or the
secrets dirs (the script refuses it in env.properties), and a reprovision makes a new one. Do not
copy it anywhere.

### Step 5 — Harbor Credentials + GitHub Actions Runners
The custom runner image is built by **your envs repo**, through a thin caller workflow that
runs the public reusable `build-runner-image.yml` on your own runners (`/new-env` scaffolds it;
template in `docs/examples/envs-repo/build-runner-image.yml`). Push Harbor credentials to that
repo **before** bootstrapping runners, so the build can push to Harbor.

```bash
# 5a. Runners on the vanilla image (the script falls back to it while Harbor has no custom image)
tools/k3s/github-action-runner.sh <env>

# 5b. Everything else in one step: Harbor creds -> envs repo, dispatch the caller workflow with
#     environment + base_domain, wait for the push, switch the RunnerDeployment to the image.
tools/k3s/runner-image.sh <env>            # --rebuild to force a new build, --skip-build to only switch
```

```bash
# 5c. Runtime base image for JVM services: library/teob-base (Temurin 25 JRE + Node 26 +
#     Claude Code CLI, images/teob-base). Applications set dockerBaseImage / FROM to
#     harbor.<base_domain>/library/teob-base:latest. Same mechanics as 5b via the caller
#     workflow build-teob-base-image.yml in the envs repo.
tools/k3s/base-image.sh <env>              # --rebuild to force a new build
```

```bash
# 5d. Optional: runners for the org's PUBLIC repos (the Default group never admits them). A runner
#     group "public" for exactly PUBLIC_RUNNER_REPOS (env.properties), a pool labelled <env>-public
#     with no cluster secrets and internet-only egress, and fork PRs held for approval. Their
#     workflows use runs-on: [self-hosted, <env>-public] -- never GitHub-hosted runners.
tools/k3s/public-runners.sh <env>          # --dry-run first
```

By hand, 5b is: `tools/k3s/registry-credentials.sh <env> <envs-repo-name>`, then
`gh workflow run build-runner-image.yml -R <org>/<envs-repo-name> -f environment=<env>
-f base_domain=<base-domain>` (both inputs required), wait (10–15 min), then
`tools/k3s/github-action-runner.sh <env>` again. A build whose large downloads stall or reset
is an MTU problem (see Troubleshooting), not a CDN problem.

The script auto-detects the custom image in Harbor and switches runners from vanilla to custom,
deleting the bootstrap deployment so GitHub can't schedule jobs on the vanilla runner. Runner
labels are `self-hosted` + the environment name; any workflow with `runs-on: [self-hosted, <env>]`
queues while this environment is down.
`RUNNER_GROUP_REPOS` in `env.properties` restricts the org's `Default` runner group (privileged dind
runners: root on the node) to the listed repos; see docs/GITOPS.md, "CI/CD".

### Step 6 — ArgoCD (GitOps)
Required — application manifests in `envs/<env>/apps/` are ArgoCD Applications.
```bash
tools/k3s/argocd.sh <env>
```
The GitOps repo URL defaults to `https://github.com/<your-github-org>/infra-envs.git` (org taken
from `github-oauth-credentials.yaml`). Override with `GITOPS_REPO_URL` in `env.properties` (or a
`REPO_URL` environment variable) if your envs repo is named or hosted differently.
ArgoCD comes up on the pinned `ARGOCD_CHART_VERSION`/`ARGOCD_IMAGE_TAG`/`ARGOCD_IMAGE_DIGEST` with the
built-in `admin` account off: log in with Dex SSO (the org's `admins` team is `role:admin`). On an
existing install the same command upgrades to the pins: follow docs/GITOPS.md, "Upgrading Argo CD",
first. Break-glass access and the `ARGOCD_FORCE_CONFLICTS` route for a server-side-apply conflict
are in docs/GITOPS.md.

### Step 7 — Observability + MySQL (independent, any order)

```bash
tools/k3s/observability.sh <env>    # Prometheus + Loki + Grafana (GitHub SSO), grafana.<HOSTNAME>
tools/k3s/mysql.sh <env>            # Percona MySQL operator + Adminer, adminer.<HOSTNAME>
```
The MySQL cluster may take 1–2 minutes to become ready after the script completes. Alert groups
come from `envs/shared/alerts/` and `envs/<env>/alerts/`; `POSTGRES_SIZE_ALERT_EXCLUDE` in
`env.properties` keeps by-design-growing databases out of the generic size alert. The Grafana admin
password stays the one in `secret/grafana` across runs (set `GRAFANA_ADMIN_PASSWORD` to choose it);
`GRAFANA_MCP=true` also ensures the Viewer service account and token of the read-only Grafana MCP
server (docs/GITOPS.md, "Read-only access for agents").
One env's Grafana can also show other envs' metrics and be framed by named origins
(`PROMETHEUS_EXPORT_ALLOWED_CIDRS`, `GRAFANA_REMOTE_PROMETHEUS`, `GRAFANA_FRAME_ANCESTORS`):
docs/GRAFANA-ACROSS-CLUSTERS.md has the order of runs.
`GRAFANA_ALLOWED_GROUPS="<org>:<team>,..."` limits Grafana's Pomerium route to those Dex groups;
unset, a route already in `pomerium-routes.yaml` keeps its access (a new one admits any signed-in user).

### Step 8 — Databases and VPN (optional)

**PostgreSQL** (CloudNativePG + pgweb):
```bash
tools/k3s/postgres.sh <env>
```
pgweb at `pgweb.<HOSTNAME>`, for the org's `admins` team only (`PGWEB_ALLOWED_GROUPS` to change) and
reachable only through Pomerium (NetworkPolicy `pgweb-from-pomerium-only`); it is a connect form,
log in with a database role. Supports `--provision-credentials <app-id>` for per-app DB users.
`PG_READONLY_ROLE=claude_ro` in `env.properties` adds a read-only login (CNPG managed role,
`pg_read_all_data`, read-only sessions; password SOPS-encrypted into the envs repo).
New clusters get `scram-sha-256` pg_hba lines. On an existing cluster that still has `md5` lines,
the script prints the patch and a check query; do not apply the patch until that query returns no
rows (docs/POSTGRES-BACKUP.md, "md5 to SCRAM").

**Point-in-time recovery** (opt-in): set `PG_WAL_ARCHIVE=minio` and put `minio` in
`UP_OPTIONAL_STEPS`. up.sh always runs minio before postgres, or you can run `tools/k3s/minio.sh <env>`
first by hand. postgres.sh then sets up four things:
- it installs the Barman Cloud plugin next to the operator;
- it creates a MinIO bucket, plus an access key that can reach only that bucket (SOPS-encrypted into
  the envs repo);
- it creates the ObjectStore (`PG_BACKUP_RETENTION`, default 7d);
- it adds the WAL archiver to a **new** cluster, plus a daily ScheduledBackup at 02:00 UTC
  (`PG_BACKUP_SCHEDULE`), which finishes before the 06:15 NAS sweep.

On an existing cluster the script prints the plugin patch and applies nothing; applying it restarts
the instance. Once the cluster is up, run the restore drill in docs/POSTGRES-BACKUP.md and record the
result. That doc also covers recovery after losing the node: restore the MinIO volume from the NAS,
then run postgres.sh with `PG_RECOVER_FROM=postgres-cluster` and a new `PG_BACKUP_SERVER_NAME`, and it
bootstraps the cluster from its backups instead of initdb.

**Apache Kafka + ScyllaDB** (journal persistence stack for kafka-journal apps) — only for
environments running apps that need it:
```bash
tools/k3s/kafka.sh <env>         # Strimzi operator + Apache Kafka 4.3.2, one KRaft node (SASL/SCRAM-SHA-512)
tools/k3s/scylla.sh <env>        # Scylla operator + single node (Cassandra API, password auth)
```
Both use static local PVs under `/data` pinned to the main node, and support `--watch` and
`--provision-credentials <app-id>`; `scylla.sh --snapshot-now` is the backup primitive. kafka.sh also
ships the `kafka-journal` Grafana dashboard (`kafka.sh <env> --dashboard-only` re-applies just that).
`kafka.sh --provision-credentials` writes the password Secrets to `secrets.plain/` (encrypt them)
and the KafkaUser to `kafka-users/<app>.yaml` (commit it; every kafka.sh run re-applies it); the
default ACLs cover names starting with `<app-id>.` (`KAFKA_ACL_PREFIX` changes that), and a rerun
keeps the password unless `--rotate-password`. The Kafbat UI is at `console.<HOSTNAME>`, read-only
by default (`KAFBAT_UI_READONLY`); kafka.sh skips it while another Ingress or route owns the
host. After first install, rerun `tools/k3s/observability.sh <env>` to load their scrape jobs and
alerts. `redpanda` is a retired step: an env that still lists it in `UP_OPTIONAL_STEPS` stops a
full `up.sh` run until it lists `kafka` instead (docs/KAFKA-JOURNAL-OPS.md "Migrating from
Redpanda": the journals have to be reset, so it is a planned cutover, not a rerun).

**AmneziaWG gateway for Nexus** — lets people outside the cluster use Nexus over a tunnel instead of
an IP allowlist. Run it after Nexus (it creates a read-only Nexus account):
```bash
tools/k3s/amneziawg.sh <env>            # --status shows the interface and the device list
```
A tunnel peer reaches one address, a proxy that serves Nexus read-only with no client credentials
at `nexus-vpn.<HOSTNAME>`; the pod forwards nothing else. People create and revoke their own device
keys at `vpn.<HOSTNAME>`, a Pomerium route for the groups in `AWG_GROUPS` (default
`<org>:vpn,<org>:admins`; create the `vpn` team first). Clients need the AmneziaWG app; the page
has install steps. The node firewall must allow the UDP port in `AWG_HOST_PORT` (default 51820).
Removing someone from the group stops new keys only: an admin revokes their devices on the page.

**WireGuard** (wg-portal VPN with web management) — only if the environment has a `wg.<HOSTNAME>`
route and a `wg-portal-secrets` secret:
```bash
tools/k3s/wireguard.sh <env>
```

### Step 9 — Nexus (artifact repository, optional)
```bash
tools/k3s/nexus.sh <env>
```
Maven `maven-releases` / `maven-snapshots` / `maven-public` (Central proxy group) and npm
`npm-private` (hosted, publish target) / `npm-proxy` (registry.npmjs.org) / `npm-public` (group of
both) at `nexus-api.<HOSTNAME>`, UI at `nexus.<HOSTNAME>` behind Pomerium. Repository URLs have the
shape `https://nexus-api.<HOSTNAME>/repository/<name>/` — publish npm packages to
`https://nexus-api.<HOSTNAME>/repository/npm-private/`, install through `.../repository/npm-public/`.
The script also activates the npm Bearer Token Realm so `npm login` works. The deployment user's
credentials land in the cluster (`nexus/nexus-deployment-credentials`), are pushed to app repos
by `registry-credentials.sh`, are injected into the runners on the next
`github-action-runner.sh` run (`NEXUS_REGISTRY` / `NEXUS_USERNAME` / `NEXUS_PASSWORD`), and are
written for local use to `envs/<env>/secrets.plain/nexus-env.sh` (gitignored).
A reprovisioned Nexus is empty. Private artifacts that were hosted only here (see Before You
Start, item 5) must be re-uploaded from the mirror taken before the wipe.

### Step 10 — Registry Credentials for App Repos
Push Harbor (and Nexus, if provisioned) robot credentials as GitHub environment secrets — once
per application repository that deploys to this environment. Without this, CI can't push images.
Then trigger each repository's CI so Harbor is populated again.
```bash
tools/k3s/registry-credentials.sh <env> <github-repo-name>
```

### Step 11 — Sync GitHub Org Secrets + host backups
```bash
tools/k3s/provision-org-secrets.sh <env>
tools/backup.sh <env>              # nightly rdiff-backup of /data to your backup host (BACKUP_* in env.properties)
tools/backup.sh <env> --run-now    # first run, then verify on the backup host
```
`backup.sh` owns a marked block in root's crontab (other entries are kept). At 05:45 it snapshots
the k3s server state into `/data/users/k3s-server-state/<date>` (root-only, newest
`BACKUP_K3S_STATE_KEEP`=3 kept): a consistent datastore copy (`sqlite3 .backup` of kine's
`state.db`, or `k3s etcd-snapshot save`), `server/token`, `server/tls/`, `server/cred/`,
`server/manifests/` and `/etc/rancher/k3s/`; the 06:00 rdiff carries it off the node. That puts
the **cluster CA private keys and the secrets-encryption key on the backup host**: without them a
datastore restore can read no Secret and every kubeconfig and node must be re-issued, so guard
the backup host's repo and the backup SSH key like the cluster itself. A failed snapshot shows
up as `NasBackupStale` for repo `<env>-k3s-server-state`.

### Step 12 — Environment-specific post-provision items
Anything the generic stack does not cover lives in the environment's own `CLAUDE.md` under
**Post-provision checklist** (hand-applied manifests, artifact re-uploads, per-app credentials,
worker rejoin, external cutovers). Read it and work through it item by item; if the environment
has no such section and you had to do something by hand, add it there — the next reprovision
should not rediscover it.

### Final Validation

```bash
tools/doctor.sh <env>                # read-only health + drift check; aim for no CRIT
kubectl get nodes                    # Node ready
kubectl get pods -A                  # All pods running
curl -sS -o /dev/null -w "%{http_code}" https://dex.<HOSTNAME>/.well-known/openid-configuration
curl -sS -o /dev/null -w "%{http_code}" https://harbor.<HOSTNAME>/api/v2.0/health
curl -sS -o /dev/null -w "%{http_code}" https://argocd.<HOSTNAME>
curl -sS -o /dev/null -w "%{http_code}" https://grafana.<HOSTNAME>/api/health
```

## Troubleshooting

- **Helm repo errors** (stale repos): `helm repo remove <name>` and retry.
- **Let's Encrypt rate limits** after repeated rebuilds (`too many certificates already issued`):
  set `ACME_STAGING=true` for the throwaway environment, or wait for the weekly window.
- **doctor.sh WARN alerting**: placeholder Alertmanager secrets are in place; nothing is
  delivered until the real ones are applied (templates in `new-env`).
- **A step died mid-Helm** (wait timeout, `http2: client connection lost` over Tailscale): check
  `helm -n <ns> status <release>`. A first install left in `failed` state must be
  `helm -n <ns> uninstall <release>` before `up.sh` can resume that step; a transient API loss
  needs nothing but a re-run (`up.sh` resumes from the checkpoint).
- **kubectl context mismatch**: all scripts validate the context matches the target env. Check
  `envs/<env>/kubeconfig.yaml` and `~/.kube/config`. A missing `kubeconfig.yaml` (fresh clone) comes
  back with `tools/sops/kubeconfig.sh restore <env>`.
- **Secrets**: plaintext lives in `secrets.plain/` (gitignored, never committed); encrypted
  copies in `secrets.sops/` are the truth. Manage with `tools/sops/encrypt.sh` / `decrypt.sh` /
  `apply.sh`. `apply.sh` uses the **current kubectl context** — verify it before applying.
- **Apps not deploying**: ArgoCD auto-syncs manifests from `envs/<env>/apps/`. If images aren't
  in Harbor yet, trigger the app's CI workflow first. If a pod waits on a Secret, Step 3 was
  skipped or the secret was never encrypted (`apply.sh --dry-run` reports it).
- **Tailscale/SSH issues after a wipe**: the script deletes the devices that earlier servers with this
  name left, and stops while one of them is still connected ("The tailnet has a connected device with the
  name ..."): when that is the server you wiped, remove the device in the Tailscale admin console, then run
  the provisioner again, without `--wipe` and `--confirm-server-name`. If "Waiting for SSH on <tailscale-ip>"
  never returns, the tailnet SSH policy is in `check` mode (browser re-auth per session): change the
  rule's action to `accept` in Access controls; the script detects this and fails fast, and
  `validate-keys.sh` reports it before a wipe.
- **installimage "Image not found"**: Hetzner renames rescue images (`.tar.gz` → `.tar.zst` in
  2026); the script resolves the Ubuntu 24.04 image at run time and lists what is available on failure. A worker that will not rejoin after
  a reprovision needs `join-worker.sh` again — the old node token is invalid.
- **A CI job dies mid-step with no log on GitHub** (job shows the step still "in progress",
  `gh api .../logs` returns BlobNotFound): the runner container was OOM-killed — `dmesg -T | grep
  oom` on the node names the process. JVM builds need more than the heap: raise
  `RUNNER_MEMORY_LIMIT` (default 16Gi) in env.properties and re-run `tools/k3s/github-action-runner.sh`.
- **Image builds on the runners stall on large downloads** (`Connection reset by peer`, CDN
  timeouts, while small requests work): MTU. Pods sit at flannel's MTU (1230 over Tailscale) and
  dockerd inside the runner pod defaults to 1500. The runner script sets ARC `dockerMTU` from a
  probe; for an existing deployment: `kubectl -n actions-runner-system patch runnerdeployment
  <env>-runners --type merge -p '{"spec":{"template":{"spec":{"dockerMTU":1230}}}}'`.
- **Runner image not detected**: the script checks Harbor via API; if the image exists but isn't
  found, check Harbor API connectivity and the robot account credentials.

## Multiple GitHub Orgs

To run an environment under a different GitHub org than your main one:

- The new org needs its **own envs repo** (may bundle infra-skills as a Git submodule, with
  `INFRA_ENVS_ROOT` set via direnv), its **own GitHub App** (same permissions as in `/new-env`),
  and its **own OAuth App** for Dex.
- infra-skills is public, so the new org needs nothing private from the original one: its envs
  repo carries the same thin `build-runner-image.yml` caller (Step 5), and its app repos call the
  public reusable workflows with `base_domain` set to that environment's domain. Only `gitops_repo`
  needs passing when the envs repo is not `<org>/infra-envs`.
- If builds must resolve artifacts from another environment's Nexus, create an authenticated
  proxy repository in the local Nexus pointing at the source Nexus `maven-public` group, add it
  to the local `maven-public` group, and whitelist the new server's outbound IPs (IPv4 **and**
  IPv6 — Hetzner servers often prefer IPv6 outbound) on the source side.
