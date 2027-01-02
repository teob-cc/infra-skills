# CI pools and rented CI servers

A **pool** is a set of labels that workflows ask for in `runs-on`, together with the pods that serve them. A pool here
is a GitHub [runner scale set](https://docs.github.com/en/actions/concepts/runners/runner-scale-sets): GitHub tells a
listener that a job waits, a pod is made for that job, and the pod is gone when the job is done. A pool may also ask for
**rented servers**: when the permanent nodes have no room, a Hetzner Cloud server is rented for the job and given back
when it stands idle.

| Part | Where it runs | What it does |
|---|---|---|
| `tools/k3s/runner-scale-sets.sh` | your machine | installs the scale-set controller and the pools |
| `tools/k3s/ci-autoscaler.sh` | your machine | installs the two parts below, shows their state, removes them |
| cluster-autoscaler | in the cluster | rents a server when a pod of a pool waits, gives it back when it is idle |
| `tools/k3s/ci-backends.sh` | your machine | installs Kafka, Scylla and PostgreSQL that jobs share, if you want them |
| the keeper (`tools/k3s/ci-pool/keeper.sh`) | on the k3s server, a systemd timer | makes keys and join tokens, lets servers in, cleans up, stops at the monthly limit |

A pool without rented servers needs only the first line.

> **State.** The scripts are tested with stand-ins for Kubernetes, Hetzner, GitHub and the server
> (`tests/ci-pool/run.sh`). They have not run against a real cluster yet. Start on a cluster that may break.

## A pool

`envs/<env>/ci-pools/<pool>.properties`, committed, without secrets. All settings are listed at the top of
`tools/k3s/runner-scale-sets.sh`.

```bash
CI_ORG=acme
CI_LABELS="self-hosted linux x64"
CI_APP_SECRET=actions-runner-system/github-credentials
CI_MAX_RUNNERS=3
CI_LEGACY_POOL=actions-runner-system/acme-runners   # the RunnerDeployment it replaces
CI_LEGACY_REPLICAS=2
```

```bash
tools/k3s/runner-scale-sets.sh <env> controller      # once; it can stand beside the old controller
tools/k3s/runner-scale-sets.sh <env> render apps     # what would be applied
tools/k3s/runner-scale-sets.sh <env> switch apps     # old pool to 0, wait for its jobs, new pool up
tools/k3s/runner-scale-sets.sh <env> status
tools/k3s/runner-scale-sets.sh <env> back apps       # new pool away, old pool back
```

- Try a pool first with labels of its own and `up`, without `CI_LEGACY_POOL`, and send it one workflow.
- After a switch, `github-action-runner.sh` brings the old pool back to life, unless it runs with `RUNNER_REPLICAS=0`.
- The pods log in at the environment's own Harbor with the Secret `harbor/harbor-robot-runner`, which `harbor.sh` makes.
  On a cluster without Harbor, set `CI_REGISTRY_LOGIN=false` and name the image in `CI_RUNNER_IMAGE`: a public one, or
  one that is on the node already. k3s imports the archives in `/var/lib/rancher/k3s/agent/images/` when it starts. Give
  such an image a fixed tag; with `:latest` the kubelet asks the registry every time.
- Every pool has a namespace `ci-<pool>`. The alerts take every namespace `ci-*` for a pool; do not use that prefix for
  anything else.

## Shared backends

Jobs that test against Kafka, Scylla or PostgreSQL can start them as containers, each job its own. With several jobs on
one server that costs memory and time. `tools/k3s/ci-backends.sh` runs one of each in the namespace `shared-ci` for all
jobs of the pools you name. The settings, `envs/<env>/ci-backends.properties`, are listed at the top of the script:

```bash
CI_BACKENDS_POOLS="apps"
CI_BACKENDS_NODE=seed
CI_BACKENDS_SWEEP_TOPICS='^acme-[a-z0-9-]+-([0-9]{10})-[0-9a-f]{32}$'
CI_BACKENDS_SWEEP_NAMES='^acme_[a-z_]+_([0-9]{10})_[0-9a-f]{16}$'
```

```bash
tools/k3s/ci-backends.sh <env> render     # what would be applied
tools/k3s/ci-backends.sh <env> up         # create or update, wait until they answer
tools/k3s/ci-backends.sh <env> status     # the pods, and what the last clean-up did
tools/k3s/ci-backends.sh <env> down       # everything away, data included
```

The pool file opens the pool's side and tells the jobs where the backends are, under names your workflow reads:

```bash
CI_BACKENDS="shared-ci/kafka:19092 shared-ci/scylla:9042 shared-ci/postgres:5432"
CI_ENV_VALUES="CI_KAFKA=kafka.shared-ci.svc.cluster.local:19092 CI_SCYLLA=scylla.shared-ci.svc.cluster.local:9042"
```

- **Only throw-away data.** There are no logins, no replicas and no backups, and a new pod starts empty. The network
  rules admit the named pools at one port each and let nothing out.
- **Jobs do not share names.** Every job makes topics, keyspaces and databases of its own, with the time of creation and
  something random in the name, and deletes them at the end. What a killed job leaves is deleted by a clean-up that runs
  every hour beside each backend: only names that match your pattern, and only when they are older than
  `CI_BACKENDS_SWEEP_AGE`. Without a pattern nothing is deleted.
- **Kafka advertises `127.0.0.1:19092`.** A client asks the broker for its address and connects to that, so the job
  must forward its own port 19092 to the broker, for instance with
  `socat TCP-LISTEN:19092,bind=127.0.0.1,fork,reuseaddr TCP:kafka.shared-ci.svc.cluster.local:19092`. A pod has its own
  127.0.0.1, so jobs do not get in each other's way.
- **`up` with a changed setting restarts that backend, empty.** Jobs that use it fail. Do it when no job runs.
- `kafka.sh`, `scylla.sh` and `postgres.sh` are for data that matters. Do not point CI at those.

## Rented servers

### What they may do

A rented server runs other people's builds with a privileged Docker daemon. **Treat every job on it as root on it.**
Hence:

- It joins as an agent, with a token that expires after 48 hours and is renewed every 24. The token can only add a node.
- Every new node starts in quarantine. The keeper lets it in when its name, its provider id and its address belong to
  one server with the pool's label; `tenant-admission.sh` stops a node from taking the taint off by itself.
- It reaches the cluster through the [gate](GATE.md) with a key of its own, as a peer with the role `node`. Its Hetzner
  firewall admits nothing from the Internet.
- Only pods of pools with `CI_BURST=true` tolerate its taint. Pods on it cannot reach Hetzner's metadata service, where
  the join token is.
- It holds the pool's own Secrets while a job runs. Give a pool only what its jobs may leak.

What follows from that for jobs:

- A rented server reaches the server with the gate and the Internet, not the other nodes. CoreDNS must run on that
  server, and so must every service in the cluster that a job uses.
- Registries and Nexus are addressed by their public hostnames (`CI_ENV_VALUES`), not by service names.
- Jobs may use [shared backends](#shared-backends) in the cluster, or others you name in the pool's `CI_BACKENDS`: it
  opens the way to exactly those pods and ports. Without it a job reaches no service in the cluster but DNS and Traefik.
  It does not reach pods on the host network. For a pool that rents servers the backends must run on the server with the
  gate. The setting opens only the pool's side: a backend of your own needs a NetworkPolicy that allows the namespace
  `ci-<pool>`, and refuses the rest when it takes connections without a login. Never name one that holds an
  application's data: every job can read and delete what the others put there.
- Its build cache starts empty. DaemonSets without a toleration (log shipping, node exporter) do not run there; the
  log of a job is on GitHub.

### Settings

`envs/<env>/ci-autoscaler.properties`; all settings are listed at the top of `tools/k3s/ci-autoscaler.sh`.

```bash
CI_BURST_FIRST_ADDRESS=10.90.0.50
CI_BURST_TYPES="cpx42 ccx23"      # the first is preferred; the next is tried when it is sold out
CI_BURST_SERVERS=1
CI_BURST_MONTHLY_LIMIT=75
CI_BURST_SSH_KEY=ops
CI_BURST_AWG_GO_URL=https://...    # amneziawg-go and awg, made by tools/gate/build-binaries.sh
CI_BURST_AWG_GO_SHA256=...
CI_BURST_AWG_URL=https://...
CI_BURST_AWG_SHA256=...
```

The two programs must lie where a new server can download them without a password. They hold no secret, and a file with
another checksum is refused.

The API token is a file, `envs/shared/secrets.plain/hetzner-cloud-token.txt` by default. Hetzner has no tokens for a
part of a project, so the token in the cluster can do everything in its project. A project of its own for CI is the
safer choice. The keeper itself acts only on servers with the label `infra-skills/ci-pool=<env>`.

### Setting it up

1. The gate runs on the k3s server, and flannel uses it: `flannel-iface` in the k3s configuration of that server is the
   gate's interface. Changing it restarts k3s and interrupts traffic between nodes; plan a window. `check` refuses
   until it is so.
2. `tools/k3s/tenant-admission.sh <env>`, enforcing (not `Warn` or `Audit`).
3. `tools/k3s/ci-autoscaler.sh <env> peers` prints the commands that reserve the gate addresses. Run them, commit the
   file, then `tools/gate/gate.sh <env> up`. The keys in that file are place holders: the keeper puts new keys on the
   running gate every day, so `gate.sh check` reports those peers as different, and `gate.sh up` puts the place holders
   back until the keeper's next run, a minute later.
4. Copy `tools/k3s/ci-pool/alerts.yml` to `envs/<env>/alerts/ci-pool.yml` and run `observability.sh`.
5. `tools/k3s/ci-autoscaler.sh <env> check`, then `up`. From here on servers may be rented.
6. `CI_BURST=true` in the pool's file, `CI_MAX_RUNNERS` to the permanent places plus the rented ones, then
   `runner-scale-sets.sh <env> up <pool>`.

To see one server rented on a cluster that has room for all jobs, fill the permanent nodes first with a pause pod that
requests the free memory, and start a job.

### A worker you join by hand

`tools/k3s/join-worker.sh` joins a permanent worker over the gate too: set `TUNNEL_IFACE=gatep0` in the worker's
`env.properties`, with `VLAN_IP` and `MASTER_VLAN_IP` as addresses in the gate's network.

### Money

- Hetzner bills a started hour, so a server stands idle for 50 minutes (`CI_BURST_IDLE`) before it is given back.
- The keeper adds up the hours of the pool's servers with Hetzner's prices. It stops renting when the month's cost comes
  within six hours of all servers of `CI_BURST_MONTHLY_LIMIT`. Running jobs finish, so the limit is not exact. Traffic
  and VAT are not counted.
- `pause` keeps running servers. `down --confirm <env>` deletes them, with the jobs on them.

```bash
tools/k3s/ci-autoscaler.sh <env> status
tools/k3s/ci-autoscaler.sh <env> pause
tools/k3s/ci-autoscaler.sh <env> resume
tools/k3s/ci-autoscaler.sh <env> down --confirm <env>
```

## When something is wrong

| Alert | First look |
|---|---|
| `CIPoolWithoutListener` | log of the controller in `arc-systems`; the GitHub App's Secret |
| `CIKeeperNotRunning` | on the k3s server: `systemctl status infra-ci-keeper.timer`, `journalctl -u infra-ci-keeper` |
| `CIKeeperProblems` | the same log: one line per problem |
| `CIServerWithoutNode` | `status`; the server's console in Hetzner: did the first-boot script stop? |
| `CINodeInQuarantine` | is it one of your servers? If not, see below |
| `CIServerRunsTooLong` | is the autoscaler paused, is a pod stuck on the node? |
| `CIBudgetStop` | which jobs ran; raise the limit or wait for the next month |
| `CIJoinTokenOld` | the keeper's log: the renewal fails |

### When a join token leaked

A stranger's node stays in quarantine and gets no pods, but the token should go. On the k3s server:

```bash
k3s token list                    # find the ones described "CI pool of <env>"
k3s token delete <token-id>
cd /var/lib/infra-ci-keeper && jq '.tokenAt = 0' state.json > s && mv s state.json   # the next run makes a new one
```

Then delete the strange node. Servers that already joined keep working.
