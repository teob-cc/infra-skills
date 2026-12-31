# CLAUDE.md

This file guides AI agents working with this repository. infra-skills provisions a complete,
self-hosted Kubernetes platform — identity/SSO, CI/CD, GitOps delivery, registries, databases,
observability — onto servers you own (Hetzner bare-metal or Cloud, or anything Ubuntu-compatible
you can SSH into). Everything runs under the operator's own accounts: their GitHub org, their
Hetzner account, their domain, their secrets. The scripts never phone home.

## Skills

- `/onboard` — first contact: from an empty directory to a provisioned platform with published
  architecture docs. Clones this repo, creates the user's envs repo, walks credentials
  (browser-assisted where available), provisions, documents.
- `/new-env` — interview the user and scaffold a new environment config (env.properties, routes,
  secret templates, SOPS setup).
- `/provision` — the full provisioning sequence for an existing environment config, in dependency
  order, with validation steps.
- `/migrate-apps` — move running apps with their Postgres data, secrets, images, routes and DNS
  to another environment (also across envs repos and orgs), with a short write freeze;
  `tools/migrate-apps.sh` does the data, freeze and DNS phases from a plan file.
- `/scope` — an entity scope: Hetzner Cloud worker nodes joined to an existing cluster that run
  their own Kafka and Scylla and nothing else (`tools/k3s/scope.sh`, docs/SCOPES.md).
- `/publish-macos-app` — not part of the platform: publish a macOS app outside the App Store
  (Developer ID certificate, notarization, a signed disk image, signing in GitHub Actions after
  an approval, a Homebrew cask). Its scripts are in the skill's own folder.

## How environment configs are discovered

Scripts find environment configs via `provision::envs_root()` (in `tools/provision-common.sh`):

1. `INFRA_ENVS_ROOT` env var (explicit override, points at an `envs/` directory)
2. `../infra-envs/envs` — sibling checkout named `infra-envs` (recommended layout)
3. `./envs` inside this repo (monorepo layout)

Each environment lives at `envs/<env>/`:

```
envs/
  <env>/
    env.properties          # HOSTNAME, EXTERNAL_IP, VLAN_IP, ACME_EMAIL (+ HCLOUD_* for cloud VMs)
    kubeconfig.yaml         # cluster-admin; written by the server-provisioning script; gitignored
    pomerium-routes.yaml    # auth-proxy routing rules
    apps/                   # ArgoCD Application manifests + Helm charts
    alerts/                 # optional Prometheus alert-group fragments (merged by observability.sh)
    ci-pools/<pool>.properties, ci-autoscaler.properties, ci-backends.properties   # optional CI pools (docs/CI-POOL.md)
    kafka-users/            # optional Strimzi KafkaUsers from kafka.sh --provision-credentials
                            #   (no secrets in them; re-applied by every kafka.sh run)
    guests/<guest>/         # optional KVM guests on the host: guest.properties + authorized_keys
                            #   or user-data.yml (public keys only; tools/kvm/guest.sh)
    secrets.plain/          # plaintext secrets — gitignored, NEVER committed
    secrets.sops/           # age-encrypted secrets — committed
                            #   (incl. `kubeconfig`: sops-binary copy, tools/sops/kubeconfig.sh)
  shared/
    alerts/                 # optional alert-group fragments applied to every environment
    secrets.plain/          # cross-env credentials (Cloudflare token, GitHub App, Hetzner token)
```

`HOSTNAME` in env.properties is the environment's base domain (e.g. `prod.example.com`). Every
service hostname is derived from it: `dex.<HOSTNAME>`, `harbor.<HOSTNAME>`, `argocd.<HOSTNAME>`,
`grafana.<HOSTNAME>`, etc. DNS is managed via the Cloudflare API (token in
`shared/secrets.plain/cloudflare.yaml`); an A record for `<HOSTNAME>` plus a wildcard
`*.<HOSTNAME>` cover everything.

## Provisioning order (summary — the `/provision` skill has the full sequence)

1. Server: `tools/provision-hetzner-baremetal.sh` or `tools/provision-hetzner-cloud.sh`; workers via `tools/k3s/join-worker.sh`
2. `tools/k3s/identity.sh` — cert-manager + Dex (GitHub OAuth) + Pomerium. Always first.
3. `tools/sops/apply.sh <env>` — the environment's committed secrets (apps reference them)
4. `tools/k3s/harbor.sh` — container registry (before runners; runners push to it)
5. `tools/k3s/registry-credentials.sh` + `tools/k3s/github-action-runner.sh --bootstrap`
6. `tools/k3s/argocd.sh` — GitOps; deploys everything in `envs/<env>/apps/`
7. `tools/k3s/observability.sh`, `tools/k3s/mysql.sh` — independent, any order
8. Optional: `postgres.sh`, `kafka.sh`, `scylla.sh`, `nexus.sh`, `amneziawg.sh`, `minio.sh`, `wireguard.sh`, `tools/backup.sh` —
   an environment lists the ones it needs in `env.properties` `UP_OPTIONAL_STEPS`; `tools/up.sh <env>`
   runs steps 2–8 in order, resumable. Env-specific leftovers live in `envs/<env>/CLAUDE.md`
   under "Post-provision checklist".

Outside this sequence: `tools/kvm/guest.sh <env> <guest> <command>` runs a virtual machine on a
host next to (or instead of) Kubernetes — `up`, `status`, `backup`, `boot-test`, `restore`, `down`
(docs/KVM-GUESTS.md). `down` needs `--confirm <guest>`; it keeps the disk and the backup sets.

`tools/gate/gate.sh <env> <command>` runs the gate of a server: an AmneziaWG tunnel end on the host,
outside Kubernetes, that operators' devices, worker nodes and backup targets dial, with a firewall
table that says what each kind of peer may reach (docs/GATE.md). Peers are a committed file,
`envs/<env>/gate/peers`; `down` needs `--confirm <env>`.

`tools/k3s/runner-scale-sets.sh <env> <command> [<pool>]` runs CI pools as GitHub runner scale sets, one
pod per job, beside or instead of `github-action-runner.sh`; pools are committed files,
`envs/<env>/ci-pools/<pool>.properties`. `tools/k3s/ci-autoscaler.sh <env> <command>` rents Hetzner servers
for jobs that wait (docs/CI-POOL.md): `up` allows spending, `down --confirm <env>` deletes the rented servers.
`tools/k3s/ci-backends.sh <env> up|down|status|render` runs one throw-away Kafka, Scylla and PostgreSQL that the
jobs of the named pools share (`envs/<env>/ci-backends.properties`); never point an application at them.

## Conventions all scripts follow

- First argument is the environment name; `provision::load_env()` loads its `env.properties`.
- Scripts validate the kubectl context matches the target environment before changing anything.
- `provision::require_tools()` checks required CLIs: kubectl, helm, sops, age, yq, jq, curl.
- Most scripts support `--skip-*` flags for individual components; data-layer scripts support
  `--watch` (live monitoring) and `--provision-credentials <app-id>` (per-app credentials written
  to `secrets.plain/`).
- Secrets workflow: `tools/sops/encrypt.sh <env>` (plain → sops), `tools/sops/decrypt.sh <env>`,
  `tools/sops/apply.sh <env>` (apply to cluster). `.sops.yaml` at the envs repo root pins the age
  recipient — replace it with the operator's own age public key.
- Helm charts for Dex, Pomerium, and Nexus are bundled at `charts/` and resolved via
  `provision::chart_path <name>`; a chart at `envs/shared/apps/<name>` in the envs repo takes
  precedence (per-installation customization).

## Guardrails — non-negotiable

- **Confirm before destruction.** `--wipe` reinstalls a server's OS; `--destroy` deletes a cloud
  server. Echo the target hostname/IP back to the user and get an explicit yes first.
- **Never commit `secrets.plain/`.** Never print secret values into the conversation; reference
  key names and file paths instead.
- **`sops/apply.sh` uses the current kubectl context.** Verify the context (or set KUBECONFIG
  explicitly) before applying secrets — the wrong context applies them to the wrong cluster.
- **Don't hardcode domains or orgs.** Hosts derive from `HOSTNAME`; the GitHub org comes from
  `github-oauth-credentials.yaml` (`stringData.githubOrg`). If you find a hardcoded value in a
  script, that's a bug worth flagging.
- One step at a time: the provisioning order exists because of real dependencies (Dex before
  everything, Harbor before runners). Don't parallelize across steps.
