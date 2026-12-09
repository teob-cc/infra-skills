# Entity scopes

An **entity scope** is a named group of K3s worker nodes joined to an existing cluster that runs
one workload and nothing else: its own Kafka (3 brokers, Strimzi), its own Scylla (3 members) and
the apps that join the scope (a Pekko service, deployed separately through Argo CD). The nodes are
Hetzner Cloud VMs in one location. A cluster can have several scopes.

The first scope is `primary` on `prod` (a bare-metal K3s server, flannel over Tailscale). It is the
test rig for Kafka transactional fencing (teob CORE-875): it is created for a test run and torn
down after it.

`tools/k3s/scope.sh <env> <scope> up|status|measure|down` runs the lifecycle; the `/scope` skill
walks through it with the confirmations.

## Why a scope looks like this

| Choice | Reason |
| --- | --- |
| Label `infra-skills/scope=<scope>` and `node-restriction.kubernetes.io/scope=<scope>` | Workloads select the scope's nodes. The kubelet cannot set the `node-restriction.kubernetes.io/*` label, so a node cannot move itself into a scope. Pods select that label. |
| Taint `infra-skills/scope=<scope>:NoSchedule` | Nothing lands on the nodes unless it tolerates the scope. Platform pods do not, so measurements and fencing tests see only the scope's load. DaemonSets that tolerate everything (node-exporter, svclb) still run there. |
| One location, a spread placement group | Low and steady latency between the members of the Kafka and Scylla clusters. Spread puts each VM on its own physical host, so one host failure takes one member. |
| A private network of its own (`SCOPE_NETWORK_RANGE`) | Tailscale finds a direct path between nodes over the private addresses instead of going through a DERP relay. It is also the baseline that `measure` compares the pod network against. |
| Its own Kafka and Scylla in namespace `scope-<scope>` | A fencing test can kill brokers, restart members and fill disks without touching the platform's Kafka or any other scope. |
| One Strimzi operator for all scopes (`strimzi-operator`) | It watches every scope namespace that exists. The platform Kafka keeps its own operator. |

## scope.properties

`envs/<env>/scopes/<scope>/scope.properties`, loaded after the env's `env.properties`
(`provision::load_scope`). A scope name is a DNS label of at most 20 characters. The nodes are
named `<scope>-1` .. `<scope>-<NODES>`.

| Key | Default | Meaning |
| --- | --- | --- |
| `NODES` | `3` | number of nodes, 1 to 10 (a spread placement group holds at most 10 servers) |
| `HCLOUD_SERVER_TYPE` | required | Hetzner Cloud server type. `provision-hetzner-cloud.sh` checks that it is available in the location and prints the price |
| `HCLOUD_LOCATION` | `hel1` | one location for every node; best in the same region as the cluster server |
| `HCLOUD_IMAGE` | `ubuntu-24.04` | OS image |
| `SCOPE_TAILSCALE_TAG` | `tag:scope-<scope>` | the nodes' tailnet tag |
| `SCOPE_NAMESPACE` | `scope-<scope>` | namespace of the scope's Kafka and Scylla |
| `SCOPE_NETWORK_RANGE` | `10.90.0.0/16` | the scope's Hetzner private network, `10.<a>.<b>.0/16..24`; not 10.0/16, 10.42 or 10.43 |
| `SCOPE_STORAGE_CLASS` | `local-path` | storage class of the Kafka and Scylla volumes (node-local disk) |
| `KAFKA_REPLICAS` / `KAFKA_RF` / `KAFKA_MIN_ISR` | `3` / `3` / `2` | brokers, replication factor and min in-sync replicas, the transaction state log included. Needs `MIN_ISR < RF <= REPLICAS <= NODES` |
| `SCYLLA_MEMBERS` / `SCYLLA_RF` | `3` / `3` | Scylla members and the keyspace replication factor `--provision-credentials` uses |

Sizing is passed through to `kafka.sh` and `scylla.sh` when the file sets it: `KAFKA_MEMORY`,
`KAFKA_HEAP`, `KAFKA_CPU_REQUEST`, `KAFKA_CPU_LIMIT`, `KAFKA_STORAGE_SIZE`, `KAFKA_VERSION`,
`SCYLLA_MEMORY_REQUEST`, `SCYLLA_MEMORY_LIMIT`, `SCYLLA_CPU_REQUEST`, `SCYLLA_SMP`,
`SCYLLA_STORAGE_SIZE`, `SCYLLA_IMAGE_TAG`. Leave room on each node for one broker, one member and the
app's pods.

Example, `envs/prod/scopes/primary/scope.properties`:

```properties
# Scope primary: the Kafka transactional-fencing rig (CORE-875). Created per test run, torn down after.
NODES=3
# 8 vCPU / 16 GB. Check stock in hel1 before a run: provision-hetzner-cloud.sh --dry-run checks the type
HCLOUD_SERVER_TYPE=cpx41
HCLOUD_LOCATION=hel1
KAFKA_MEMORY=4Gi
KAFKA_HEAP=2g
SCYLLA_MEMORY_REQUEST=4Gi
SCYLLA_MEMORY_LIMIT=5Gi
SCYLLA_SMP=2
```

## Owner actions (once per env, before the first `up`)

1. **Hetzner Cloud token** of the operating org's project in
   `envs/shared/secrets.plain/hetzner-cloud-token.txt` (or its sops copy, or `HCLOUD_TOKEN_FILE`).
   `scope.sh` checks only that the file is there.
2. **Tailnet policy** for `tag:scope-<scope>` (and `tagOwners` for it, owned by the Tailscale API
   key's user). The grants:
   - node → server: tcp 6443 (API), udp 8472 (flannel VXLAN), tcp 443
   - server → node: udp 8472, tcp 10250 (kubelet: logs, exec), tcp 9100 (node-exporter)
   - node ↔ node: udp 8472
3. The scope file above, committed to the envs repo.

No `NODE_REGISTRATION_ALLOWLIST` entry is needed. A scope node registers quarantined
(`infra-skills/quarantine=true:NoExecute`), and `join-worker.sh`, acting as cluster admin, lifts the
taint once the node's InternalIP checks out, as for every platform worker. `up` waits until the
quarantine is gone. An allowlist entry such as `primary-*` would only weaken registration: anyone
holding an agent token could then register an unquarantined `primary-99`.

## Lifecycle

```bash
tools/k3s/scope.sh <env> <scope> up --dry-run    # the plan; provision-hetzner-cloud.sh prints its API calls
tools/k3s/scope.sh <env> <scope> up              # asks for the go, then nodes + data layer
tools/k3s/scope.sh <env> <scope> status          # nodes, pods on them that are not the scope's, Kafka, Scylla
tools/k3s/scope.sh <env> <scope> measure         # ping + iperf3, report + latency gate
tools/k3s/scope.sh <env> <scope> down            # type the scope name; everything goes
```

- **up**: preflight (kubectl context, scope file, token). Then it creates the nodes one
  after the other with `provision-hetzner-cloud.sh <env> --scope-worker <scope>-<n>`, skipping nodes
  already Ready with the scope label. It waits until every node is Ready, labelled and tainted with
  no `infra-skills/quarantine` taint left, then creates the namespace `scope-<scope>` (labelled
  `infra-skills/scope=<scope>`). After that come `kafka.sh` and `scylla.sh` in scope mode and the
  namespace's NetworkPolicies, and it prints the addresses. `--nodes-only` and `--data-only` split
  the run. A failed run resumes where it stopped.
- **status** is read-only. It exits 1 when a pod that is not the scope's runs on a scope node.
- **measure** starts two pods on each node, pinned there, with the scope's toleration and
  nodeSelector: one on the pod network, and one on the host network that runs iperf3 bound to the
  node's private address. It
  pings every pair (`--count`, default 50, 0.2 s apart) and runs iperf3 between them (`--duration`,
  default 20s), both pod to pod and node to node over the private network. It also pings the control
  plane from every node. The report goes to `envs/<env>/scopes/<scope>/measure-<UTC>.md`
  (min/avg/p99/max, loss, Mbit/s). The pods are deleted when the run ends, however it ends. The image
  is `nicolaka/netshoot:v0.13` (pinned by tag; set `SCOPE_MEASURE_IMAGE` to a digest where policy
  requires it).
- **down** echoes the env, the node names and the namespaces, and needs the scope name typed (or
  `--yes`). It deletes in reverse order. The scope's app namespaces go only with `--with-apps`;
  without it, `down` stops and lists them. Then the KafkaTopics and KafkaUsers (while the entity
  operator still runs to clear their finalizers), the Kafka and node pools, the ScyllaCluster, and
  the namespace. The Strimzi operator is pointed at the scope namespaces that are left (a `kafka.sh`
  run for one of those scopes, which re-applies its Kafka unchanged); with none left, its release
  is uninstalled and the CRDs stay. Last, `provision-hetzner-cloud.sh <env> --scope-destroy <scope>
  --confirm <scope>` removes the nodes and the scope's servers, firewall, placement group and
  network. A missing piece only warns. `down` exits 0 when nothing of the scope is left in the
  cluster.

`--dry-run` works with every command: it prints what would run and changes nothing. Reads still
run.

### Teardown check

After `down`, all of these must be empty:

- Hetzner: servers, firewalls, placement groups and networks labelled `scope=<scope>`
  (`provision-hetzner-cloud.sh <env> --scope-destroy <scope> --dry-run` lists what is left)
- the tailnet: no device `<scope>-<n>` (admin console, or the API device list)
- `kubectl get nodes -l infra-skills/scope=<scope>` and `kubectl get ns scope-<scope>`

## An app in a scope

An app joins a scope with its namespace and its pods:

```yaml
# the namespace
metadata:
  labels:
    infra-skills/scope: primary
# every pod (Deployment/StatefulSet template)
spec:
  nodeSelector:
    node-restriction.kubernetes.io/scope: primary
  tolerations:
    - {key: infra-skills/scope, operator: Equal, value: primary, effect: NoSchedule}
  affinity:                     # one replica per node, like the brokers
    podAntiAffinity:
      requiredDuringSchedulingIgnoredDuringExecution:
        - labelSelector: {matchLabels: {app.kubernetes.io/name: <app>}}
          topologyKey: kubernetes.io/hostname
```

- Kafka bootstrap: `kafka-kafka-bootstrap.scope-<scope>.svc.cluster.local:9093` (SASL_PLAINTEXT,
  SCRAM-SHA-512).
- Scylla contact point: `scylla-client.scope-<scope>.svc.cluster.local:9042`.
- Credentials, written to the env's `secrets.plain/` like any other app's:
  ```bash
  NAMESPACE_KAFKA=scope-<scope> KAFKA_SCOPE=<scope> KAFKA_TXN_PREFIX=<prefix> tools/k3s/kafka.sh <env> --provision-credentials <app>
  NAMESPACE_SCYLLA=scope-<scope> SCYLLA_SCOPE=<scope> SCYLLA_RF=3 tools/k3s/scylla.sh <env> --provision-credentials <app>
  ```
  `KAFKA_TXN_PREFIX` adds an ACL for transactional ids with that prefix (a Pekko persistence plugin
  names its producers' transactional ids itself).

The scope namespace's NetworkPolicies deny ingress except from the namespace itself, from
namespaces labelled `infra-skills/scope=<scope>`, from Prometheus (`observability`) and from the
Strimzi and Scylla operators. They carry `app.kubernetes.io/managed-by=infra-skills-scope`, so
`network-policies.sh` leaves them alone. NetworkPolicies add up, and Strimzi generates its own for
each Kafka cluster: a listener without `networkPolicyPeers` is open to every namespace on its port
(9093). In scope mode `kafka.sh` names the peers of the `internal` listener (the scope namespace and
namespaces labelled `infra-skills/scope=<scope>`), so the listener is fenced the same way.

## The latency gate

`measure` compares the pod network (flannel VXLAN over Tailscale) with the private network. It
prints

```
GATE: consider hostNetwork on the private network (follow-up)
```

when the worst pod-to-pod RTT p99 is above 1 ms or above twice the worst private-network p99. Then
the Tailscale/flannel path costs the fencing test more than it should, and the follow-up is to run
the scope's Kafka and Scylla on the host network, over the private addresses. Otherwise it prints
`GATE: pass`.

## Cost

Hetzner bills Cloud servers by the hour. `provision-hetzner-cloud.sh` prints the server type's price
when it checks the type. Tear the scope down after a run; `tools/doctor.sh <env>` reports a scope
with no nodes as INFO `down`, which is the normal state between runs.

## Limits

- At most 10 nodes per scope (one spread placement group).
- One location per scope.
- One Strimzi operator per cluster: the scopes share the release in `strimzi-operator`. An env that
  already runs `kafka.sh`'s default Kafka (with its operator in `kafka`, as on test) has a second
  release whose cluster-scoped roles would collide; `scope.sh up` stops before creating anything.
- Hetzner server names are unique per project, and scope nodes are named `<scope>-<n>`. Two envs
  that share one Hetzner project cannot both have a scope of the same name: give them distinct
  scope names.
- The node-to-node part of `measure` (hostNetwork iperf3 over the private network) relies on the
  node's ufw allowing `SCOPE_NETWORK_RANGE`. `provision-hetzner-cloud.sh --scope-worker` adds
  `ufw allow from <SCOPE_NETWORK_RANGE>` on scope nodes.
- `local-path` volumes live on the node: when a node is replaced, its broker and member come back
  empty and re-replicate.
- `doctor.sh` checks every scope: nodes labelled and tainted, no lingering quarantine taint
  (WARN), no pod on a scope node that is neither the scope's nor a DaemonSet's (CRIT).
