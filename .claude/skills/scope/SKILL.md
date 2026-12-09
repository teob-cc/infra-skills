---
name: scope
description: Create, check, measure and tear down an entity scope, a group of Hetzner Cloud worker nodes joined to an existing K3s cluster that runs its own 3-broker Kafka and 3-member Scylla and nothing else (first use, the Kafka fencing rig "primary" on prod). Use when the user asks for an entity scope, scope nodes, a rig on the cluster, a worker group with its own Kafka/Scylla, or to measure or tear one down.
argument-hint: "<env> <scope> [up|status|measure|down]"
---

# Entity scopes

A scope is `envs/<env>/scopes/<scope>/scope.properties` plus `tools/k3s/scope.sh`. docs/SCOPES.md
has the design, every key, the owner actions and how an app joins. This skill is the order of work
and the checks. If no env or scope is given, list `envs/*/scopes/*/` and ask which one.

Creating VMs and joining them to a live cluster is outward-facing: it costs money hourly and changes
a production cluster. **Get the user's explicit go before `up`**, after showing the plan. Destruction
needs the scope name typed by the user (or their explicit "yes, tear down <scope>" before you pass
`--yes`). Echo the env and the node names back first.

## Before you start

1. Read `envs/<env>/env.properties` and the scope file. `HCLOUD_SERVER_TYPE` is required; `NODES`
   is at most 10. If the scope file is missing, write it from the example in docs/SCOPES.md and ask
   about the server type (check stock in the location).
2. Owner actions, once per env (docs/SCOPES.md, "Owner actions"). Ask the user to confirm each one.
   Do not change their tailnet policy yourself:
   - the Hetzner Cloud token file (`envs/shared/secrets.plain/hetzner-cloud-token.txt` or its sops
     copy). Name the file; never print it;
   - the tailnet policy grants for `tag:scope-<scope>`: node → server tcp 6443, udp 8472, tcp 443;
     server → node udp 8472, tcp 10250, tcp 9100; node ↔ node udp 8472;
   No registration allowlist entry: scope nodes register quarantined, and `join-worker.sh` lifts
   the quarantine after its InternalIP check, as for every platform worker. Do not add `<scope>-*`
   to `NODE_REGISTRATION_ALLOWLIST`; it would let any agent-token holder register unquarantined
   nodes.
3. `kubectl config current-context` must name the env. The script checks this too.

## Steps

1. **Plan**: `tools/k3s/scope.sh <env> <scope> up --dry-run`. Show the user the node names, the
   server type and price (`provision-hetzner-cloud.sh` prints them), the location, and the
   kafka.sh/scylla.sh calls. Ask for the go.
2. **Up**: `tools/k3s/scope.sh <env> <scope> up --yes` (after the go). The nodes are created one
   after the other. A failed run resumes when re-run: Ready nodes are skipped. To split the run, use
   `--nodes-only`, then `--data-only`.
3. **Verify**, in this order:
   - [ ] `scope.sh <env> <scope> status`: every node Ready, labelled `infra-skills/scope=<scope>` and
     `node-restriction.kubernetes.io/scope=<scope>`, tainted `infra-skills/scope=<scope>:NoSchedule`,
     no quarantine taint
   - [ ] the same output: no FOREIGN pod (only the scope's and DaemonSet pods on scope nodes)
   - [ ] Kafka Ready with 3 broker pods ready; `transaction.state.log.replication.factor=3`,
     `transaction.state.log.min.isr=2`, `min.insync.replicas=2` in the Kafka config; the KRaft quorum
     in the `--watch health` part. The topic itself, once a producer has used transactions:
     `kafka-topics.sh --describe --topic __transaction_state` on a broker (RF 3, ISR of 3)
   - [ ] Scylla: `members UN: 3/3`
   - [ ] `scope.sh <env> <scope> measure`: the report path and the GATE line. If the gate says
     "consider hostNetwork", tell the user. It is a follow-up, not a stop
   - [ ] `tools/doctor.sh <env>`: `scope:<scope>` OK, nothing new in WARN/CRIT
4. **Apps**: the app's namespace gets `infra-skills/scope=<scope>`, its pods get the nodeSelector and
   toleration (docs/SCOPES.md, "An app in a scope"), and its credentials come from
   `kafka.sh --provision-credentials` and `scylla.sh --provision-credentials` in scope mode. The app
   is deployed through Argo CD, not by this skill.
5. **Down**, after the run, with the name typed:
   `tools/k3s/scope.sh <env> <scope> down` (interactive) or `--yes` after the user's explicit go.
   App namespaces of the scope block it. Delete them only with `--with-apps`, after the user named
   them for deletion. `--dry-run` first if the user wants to see the order.

## Teardown verification

- [ ] `down` ended with "nothing of scope <scope> remains in the cluster" (exit 0)
- [ ] `kubectl get nodes -l infra-skills/scope=<scope>`: none; `kubectl get ns scope-<scope>`: NotFound
- [ ] Hetzner: no servers, firewalls, placement groups or networks labelled `scope=<scope>`
  (`tools/provision-hetzner-cloud.sh <env> --scope-destroy <scope> --dry-run` shows nothing left to
  delete)
- [ ] Tailscale: no device `<scope>-<n>` left
- [ ] `tools/doctor.sh <env>`: `scope:<scope>` INFO `down`
- [ ] the measure reports in `envs/<env>/scopes/<scope>/` committed, if the user wants them kept

## Troubleshooting

- **Nodes never get Ready / keep the quarantine taint**: `kubectl describe node <scope>-<n>`; the
  join log of `provision-hetzner-cloud.sh` (`join-worker.sh` lifts the quarantine only after the
  node's InternalIP checks out). Do the tailnet grants include udp 8472 both ways?
- **measure has no node-to-node rows or iperf3 fails on the private network**: the node's ufw must
  allow `SCOPE_NETWORK_RANGE`; the scope worker provisioning adds that rule.
- **kafka.sh fails on the operator**: one Strimzi operator (`strimzi-operator`) watches every scope
  namespace that exists. A namespace stuck in Terminating breaks its Helm upgrade:
  `kubectl get ns scope-<other> -o yaml`.
- **down leaves the namespace Terminating**: a KafkaTopic or ScyllaCluster finalizer whose operator
  is gone. Look with `kubectl -n scope-<scope> get kafkatopics,scyllaclusters -o yaml`. Clear the
  finalizer only with the user's go, then re-run `down`.
