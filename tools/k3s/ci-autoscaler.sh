#!/usr/bin/env bash
# Values of env.properties and of ci-autoscaler.properties are read by name only.
# shellcheck disable=SC2153,SC2154
set -euo pipefail

# Rented servers for CI (docs/CI-POOL.md): while a job of a pool with CI_BURST=true (runner-scale-sets.sh) waits for
# room, cluster-autoscaler rents a Hetzner Cloud server for it, and gives it back when it has stood idle. Two parts:
#   - cluster-autoscaler in the cluster (namespace cluster-autoscaler). It holds the API token, no join token of its own
#     making and no tunnel key of the gate
#   - the keeper (ci-pool/keeper.sh), a systemd timer on the server that runs k3s and the gate. It makes the keys and the
#     join token, lets rented servers in, cleans up, and stops renting at the monthly limit
#
# Settings: envs/<env>/ci-autoscaler.properties, committed, no secret in it:
#
#   CI_BURST_FIRST_ADDRESS  first of the gate addresses of rented servers; servers x types addresses in a row are used.
#                           They must be peers with the role "node" of the environment's gate: see "peers"
#   CI_BURST_TYPES          server types, the preferred one first (x86). When one is sold out the next is tried
#   CI_BURST_SERVERS        most servers at once, 1-5 (default 1)
#   CI_BURST_MONTHLY_LIMIT  euros per month without VAT. Near it no new server is rented
#   CI_BURST_LOCATION       Hetzner location (default hel1)
#   CI_BURST_IMAGE          default ubuntu-24.04
#   CI_BURST_SSH_KEY        name of an SSH key in the Hetzner project. Without one Hetzner mails a root password. The
#                           firewall admits nothing, SSH neither
#   CI_BURST_TOKEN_FILE     file with the API token, relative to envs/ (default shared/secrets.plain/hetzner-cloud-token.txt)
#   CI_BURST_IDLE           how long a server stands idle before it is given back (default 50m: a started hour is paid)
#   CI_BURST_AWG_GO_URL, CI_BURST_AWG_GO_SHA256   where a server downloads amneziawg-go, and its checksum
#   CI_BURST_AWG_URL, CI_BURST_AWG_SHA256         the same for awg (tools/gate/build-binaries.sh makes both)
#
# Usage: ci-autoscaler.sh <env> <command> [--ssh-host <address>] [--ssh-user <login>] [--ssh-key <path>]
#
#   peers      print the gate commands that reserve the addresses. The keeper replaces the keys in them
#   render     print the manifest and the keeper's settings; needs no cluster and shows no secret
#   check      everything "up" checks, and the API server's dry run. Changes nothing
#   up         install or update both parts. From then on servers may be rented
#   pause      rent nothing more and give nothing back (running servers stay, and cost money)
#   resume     go on
#   status     servers, cost of this month, problems
#   down --confirm <env>   delete the rented servers and both parts. Jobs that run on them fail

REPO_ROOT="$(cd "$(dirname "$0")"/../.. && pwd)"
# shellcheck disable=SC1091
source "$REPO_ROOT/tools/provision-common.sh"

# The minor version should follow the cluster's.
AUTOSCALER_IMAGE="registry.k8s.io/autoscaling/cluster-autoscaler:v1.36.2"
NAMESPACE="cluster-autoscaler"
NAME="ci-autoscaler"
API="https://api.hetzner.cloud/v1"
SOURCES="$REPO_ROOT/tools/k3s/ci-pool"

log() { echo "[ci-autoscaler] $*"; }
err() { echo "[ci-autoscaler:error] $*" >&2; }
die() { err "$*"; exit 1; }
usage() { sed -n '/^# Usage/,/^$/p' "$0" | sed 's/^# \{0,1\}//' >&2; exit 1; }

[[ -n "${1:-}" && -n "${2:-}" ]] || usage
provision::load_env "$1" || die "Environment '$1' not found"
COMMAND="$2"
shift 2
CONFIRM="" SSH_HOST="${EXTERNAL_IP:-}" SSH_USER=root SSH_KEY=""
while [[ $# -gt 0 ]]; do
  [[ -n "${2:-}" ]] || die "$1 needs a value"
  case "$1" in
    --confirm) CONFIRM="$2" ;;
    --ssh-host) SSH_HOST="$2" ;;
    --ssh-user) SSH_USER="$2" ;;
    --ssh-key) SSH_KEY="$2" ;;
    *) die "Unknown option: $1" ;;
  esac
  shift 2
done
command -v jq >/dev/null 2>&1 || die "jq not found"
TMP=$(umask 077; mktemp -d)
trap 'rm -rf "$TMP"' EXIT

ENVS="$(provision::envs_root)"
SETTINGS="$ENVS/$ENV_NAME/ci-autoscaler.properties"
FIREWALL="ci-$ENV_NAME"

need() { # <name> <regular expression>
  [[ "${!1:-}" =~ $2 ]] || die "$1 is missing or not usable in $SETTINGS: '${!1:-}'"
}
load_settings() {
  local var
  [[ -f "$SETTINGS" ]] || die "No $SETTINGS"
  # The settings are what the file says, never what the operator's shell happens to hold.
  for var in $(compgen -v CI_BURST_); do unset "$var"; done
  # shellcheck disable=SC1090
  source "$SETTINGS"
  CI_BURST_SERVERS="${CI_BURST_SERVERS:-1}" CI_BURST_LOCATION="${CI_BURST_LOCATION:-hel1}"
  CI_BURST_IMAGE="${CI_BURST_IMAGE:-ubuntu-24.04}" CI_BURST_IDLE="${CI_BURST_IDLE:-50m}"
  need CI_BURST_FIRST_ADDRESS '^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$'
  need CI_BURST_TYPES '^[a-z0-9]+( [a-z0-9]+)*$'
  need CI_BURST_SERVERS '^[1-5]$'
  need CI_BURST_MONTHLY_LIMIT '^[1-9][0-9]{0,3}$'
  need CI_BURST_LOCATION '^[a-z0-9]+$'
  need CI_BURST_IMAGE '^[a-z0-9.-]+$'
  need CI_BURST_IDLE '^[1-9][0-9]*m$'
  need CI_BURST_SSH_KEY '^[A-Za-z0-9@._-]+$'
  need CI_BURST_AWG_GO_URL '^https://[^[:space:]]+$'
  need CI_BURST_AWG_GO_SHA256 '^[0-9a-f]{64}$'
  need CI_BURST_AWG_URL '^https://[^[:space:]]+$'
  need CI_BURST_AWG_SHA256 '^[0-9a-f]{64}$'
  [[ "$ENV_NAME" =~ ^[a-z0-9-]{1,20}$ ]] || die "The environment's name does not fit in a server's name: $ENV_NAME"
  # One group per place and type, each with an address of its own: the autoscaler gives every server of a group the same
  # first-start script, so a group with an address and a key can have only one server.
  GROUPS_J=$(jq -cn --arg env "$ENV_NAME" --arg first "$CI_BURST_FIRST_ADDRESS" --arg types "$CI_BURST_TYPES" --argjson n "$CI_BURST_SERVERS" '
    ($types | split(" ")) as $t | ($first | split(".")) as $a
    | [range($n) as $s | range($t | length) as $i | {name: "ci-\($env)-\($s + 1)-\($t[$i])", type: $t[$i],
        address: (($a[0:3] | join(".")) + "." + "\(($a[3] | tonumber) + $s * ($t | length) + $i)")}]')
  jq -e 'all(.[]; (.address | split(".") | map(tonumber) | all(.[]; . < 255)))' >/dev/null <<<"$GROUPS_J" ||
    die "The addresses from $CI_BURST_FIRST_ADDRESS on do not fit in one /24"
  jq -e '(map(.type) | unique | length) * ('"$CI_BURST_SERVERS"') == length' >/dev/null <<<"$GROUPS_J" || die "CI_BURST_TYPES names a type twice"
}

# --- Hetzner ----------------------------------------------------------------------------------------------------------
HCLOUD_TOKEN="" # never the one of the operator's shell: that may be of any project
read_token() { provision::without_xtrace _read_token; }
_read_token() {
  local file="${CI_BURST_TOKEN_FILE:-shared/secrets.plain/hetzner-cloud-token.txt}"
  [[ "$file" == /* ]] || file="$ENVS/$file"
  [[ -f "$file" ]] || die "No Hetzner API token in $file (tools/sops/decrypt.sh writes it)"
  HCLOUD_TOKEN=$(tr -d '[:space:]' <"$file")
  [[ "$HCLOUD_TOKEN" =~ ^[A-Za-z0-9]+$ ]] || die "Not an API token: $file"
}
HTTP=""
api() { provision::without_xtrace _api "$@"; } # <method> <path> [<body>]; the answer is in $TMP/answer, the status in HTTP
_api() {
  local -a data=()
  [[ -z "${3:-}" ]] || data=(-H "Content-Type: application/json" --data-binary "$3")
  HTTP=$(curl -sS -X "$1" --max-time 30 -o "$TMP/answer" -w '%{http_code}' \
    -K <(printf 'header = "Authorization: Bearer %s"\n' "$HCLOUD_TOKEN") ${data[@]+"${data[@]}"} "$API$2") || HTTP=000
}
api_ok() { api "$@"; [[ "$HTTP" == 2?? ]] || die "Hetzner answers HTTP $HTTP to $1 $2: $(jq -r '.error.message // ""' "$TMP/answer" 2>/dev/null)"; }

check_hetzner() {
  local type
  api_ok GET "/ssh_keys?name=$(jq -rn --arg n "$CI_BURST_SSH_KEY" '$n | @uri')"
  jq -e '.ssh_keys | length == 1' "$TMP/answer" >/dev/null || die "No SSH key named $CI_BURST_SSH_KEY in the Hetzner project"
  for type in $CI_BURST_TYPES; do
    api_ok GET "/server_types?name=$type"
    jq -e --arg l "$CI_BURST_LOCATION" '.server_types[0] | .architecture == "x86" and any(.prices[]; .location == $l)' "$TMP/answer" >/dev/null ||
      die "$type is not an x86 server type of $CI_BURST_LOCATION"
  done
  api_ok GET "/images?name=$CI_BURST_IMAGE&architecture=x86"
  jq -e '.images | length > 0' "$TMP/answer" >/dev/null || die "No image $CI_BURST_IMAGE"
  api_ok GET "/firewalls?name=$FIREWALL"
  jq -e 'all(.firewalls[]; all(.rules[]; .direction != "in"))' "$TMP/answer" >/dev/null || die "The firewall $FIREWALL admits something; it must have no inbound rule"
}
ensure_firewall() { # a firewall without inbound rules drops everything that comes in
  api_ok GET "/firewalls?name=$FIREWALL"
  jq -e '.firewalls | length == 0' "$TMP/answer" >/dev/null || return 0
  api_ok POST /firewalls "$(jq -cn --arg n "$FIREWALL" --arg env "$ENV_NAME" '{name: $n, rules: [], labels: {"infra-skills/ci-pool": $env}}')"
  log "Made the firewall $FIREWALL: nothing comes in"
}

# --- the cluster ------------------------------------------------------------------------------------------------------
render_manifest() {
  jq -n --arg ns "$NAMESPACE" --arg name "$NAME" --arg image "$AUTOSCALER_IMAGE" --arg env "$ENV_NAME" --argjson groups "$GROUPS_J" \
    --arg loc "$CI_BURST_LOCATION" --arg idle "$CI_BURST_IDLE" --arg key "$CI_BURST_SSH_KEY" --arg fw "$FIREWALL" --arg types "$CI_BURST_TYPES" '
    {app: $name} as $l | {name: $name, namespace: $ns} as $m
    | def rule($g; $r; $v): {apiGroups: $g, resources: $r, verbs: $v};
      ["get", "list", "watch"] as $read
    | {apiVersion: "v1", kind: "List", items: [
      {apiVersion: "v1", kind: "Namespace", metadata: {name: $ns, labels: {"pod-security.kubernetes.io/enforce": "restricted"}}},
      {apiVersion: "v1", kind: "ServiceAccount", metadata: $m},
      {apiVersion: "rbac.authorization.k8s.io/v1", kind: "ClusterRole", metadata: {name: $name}, rules: [
        rule([""]; ["nodes"]; $read + ["update", "patch", "delete"]),
        rule([""]; ["pods", "services", "replicationcontrollers", "persistentvolumeclaims", "persistentvolumes", "namespaces"]; $read),
        rule([""]; ["pods/eviction"]; ["create"]),
        rule([""]; ["pods/status"]; ["update", "patch"]),
        rule(["", "events.k8s.io"]; ["events"]; ["create", "patch"]),
        rule(["apps"]; ["daemonsets", "replicasets", "statefulsets"]; $read),
        rule(["batch"]; ["jobs", "cronjobs"]; $read),
        rule(["policy"]; ["poddisruptionbudgets"]; $read),
        rule(["storage.k8s.io"]; ["storageclasses", "csinodes", "csidrivers", "csistoragecapacities", "volumeattachments"]; $read),
        rule(["resource.k8s.io"]; ["resourceclaims", "resourceslices", "deviceclasses"]; $read)]},
      {apiVersion: "rbac.authorization.k8s.io/v1", kind: "ClusterRoleBinding", metadata: {name: $name},
        roleRef: {apiGroup: "rbac.authorization.k8s.io", kind: "ClusterRole", name: $name}, subjects: [{kind: "ServiceAccount", name: $name, namespace: $ns}]},
      {apiVersion: "rbac.authorization.k8s.io/v1", kind: "Role", metadata: $m, rules: [
        rule([""]; ["configmaps"]; $read + ["create", "update", "patch"])]},
      {apiVersion: "rbac.authorization.k8s.io/v1", kind: "RoleBinding", metadata: $m,
        roleRef: {apiGroup: "rbac.authorization.k8s.io", kind: "Role", name: $name}, subjects: [{kind: "ServiceAccount", name: $name, namespace: $ns}]},
      {apiVersion: "networking.k8s.io/v1", kind: "NetworkPolicy", metadata: $m, spec: {podSelector: {}, policyTypes: ["Ingress"]}},
      {apiVersion: "v1", kind: "ConfigMap", metadata: {name: "cluster-autoscaler-priority-expander", namespace: $ns},
        # The highest number wins.
        data: {priorities: ($types | split(" ") | reverse | to_entries | map("\((.key + 1) * 10):\n  - ^ci-\($env)-[0-9]-\(.value)$\n") | join(""))}},
      # No replicas and no MAX_NODES_TOTAL here: the keeper sets both. Until it has written the Secret
      # <name>-nodes the pod cannot start.
      {apiVersion: "apps/v1", kind: "Deployment", metadata: ($m + {labels: $l}), spec: {
        strategy: {type: "Recreate"}, selector: {matchLabels: $l}, template: {metadata: {labels: $l}, spec: {
          serviceAccountName: $name, priorityClassName: "system-cluster-critical",
          securityContext: {runAsNonRoot: true, runAsUser: 65532, runAsGroup: 65532, fsGroup: 65532, seccompProfile: {type: "RuntimeDefault"}},
          containers: [{name: "autoscaler", image: $image,
            command: (["./cluster-autoscaler", "--cloud-provider=hetzner", "--namespace=\($ns)", "--leader-elect=false",
              "--expander=priority", "--max-nodes-total=$(MAX_NODES_TOTAL)", "--max-node-provision-time=15m",
              "--scale-down-unneeded-time=\($idle)", "--scale-down-unready-time=20m", "--startup-taint=infra-skills/quarantine",
              # From level 5 on it may log the first-start script, keys included.
              "--v=2"] + [$groups[] | "--nodes=0:1:\(.type):\($loc):\(.name)"]),
            env: [{name: "HCLOUD_TOKEN", valueFrom: {secretKeyRef: {name: "\($name)-token", key: "token"}}},
              {name: "HCLOUD_CLUSTER_CONFIG_FILE", value: "/config/cluster.json"}, {name: "HCLOUD_SSH_KEY", value: $key},
              {name: "HCLOUD_FIREWALL", value: $fw}, {name: "HCLOUD_PUBLIC_IPV4", value: "true"}, {name: "HCLOUD_PUBLIC_IPV6", value: "false"}],
            resources: {requests: {cpu: "50m", memory: "128Mi"}, limits: {memory: "512Mi"}},
            securityContext: {allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: {drop: ["ALL"]}},
            volumeMounts: [{name: "config", mountPath: "/config", readOnly: true}]}],
          volumes: [{name: "config", secret: {secretName: "\($name)-nodes"}}]}}}}]}'
}
render_config() { # <k3s version> <JSON list of the API server's other addresses>
  # The gate is the server's own; what differs per environment is read the way gate.sh does.
  local subnet="${GATE_SUBNET:-}" iface="${GATE_IFACE:-gate0}" port="${GATE_PORT:-}" endpoint="${GATE_ENDPOINT:-${EXTERNAL_IP:-}}" server
  [[ "$subnet" =~ ^([0-9]+\.[0-9]+\.[0-9]+)\.0/24$ ]] || die "GATE_SUBNET in env.properties is not a /24: '$subnet' (docs/GATE.md)"
  [[ "$CI_BURST_FIRST_ADDRESS" == "${BASH_REMATCH[1]}."* ]] || die "CI_BURST_FIRST_ADDRESS is not in GATE_SUBNET $subnet"
  server="${GATE_ADDRESS:-${BASH_REMATCH[1]}.1}"
  [[ "$port" =~ ^[0-9]+$ && -n "$endpoint" ]] || die "GATE_PORT and EXTERNAL_IP or GATE_ENDPOINT are needed in env.properties"
  jq -n --arg env "$ENV_NAME" --arg ns "$NAMESPACE" --arg name "$NAME" --argjson groups "$GROUPS_J" --argjson n "$CI_BURST_SERVERS" \
    --argjson limit "$CI_BURST_MONTHLY_LIMIT" --arg loc "$CI_BURST_LOCATION" --arg image "$CI_BURST_IMAGE" --arg k3s "$1" --argjson nat "$2" \
    --arg iface "$iface" --arg server "$server" --arg endpoint "$endpoint:$port" --argjson mtu "${GATE_MTU:-1280}" \
    --arg gu "$CI_BURST_AWG_GO_URL" --arg gs "$CI_BURST_AWG_GO_SHA256" --arg u "$CI_BURST_AWG_URL" --arg s "$CI_BURST_AWG_SHA256" '{
      env: $env, namespace: $ns, deployment: $name, location: $loc, image: $image, maxServers: $n, monthlyLimit: $limit,
      k3sVersion: $k3s, natIps: ($nat - [$server]),
      gate: {iface: $iface, conf: "/etc/infra-gate/gate.conf", server: $server, endpoint: $endpoint, mtu: $mtu},
      awg: {goUrl: $gu, goSha256: $gs, url: $u, sha256: $s}, groups: $groups}'
}
render_units() { # <directory>
  cat >"$1/infra-ci-keeper.service" <<'EOF'
# Managed by infra-skills tools/k3s/ci-autoscaler.sh.
[Unit]
Description=Keeper of the rented CI servers
After=k3s.service

[Service]
Type=oneshot
Environment=PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
ExecStart=/usr/local/lib/infra-ci-keeper/keeper.sh run
TimeoutStartSec=10min
EOF
  cat >"$1/infra-ci-keeper.timer" <<'EOF'
# Managed by infra-skills tools/k3s/ci-autoscaler.sh.
[Unit]
Description=Keeper of the rented CI servers, every minute

[Timer]
OnBootSec=2min
OnUnitActiveSec=1min
AccuracySec=5s

[Install]
WantedBy=timers.target
EOF
}
cluster_facts() { # sets K3S_VERSION and NAT_J
  K3S_VERSION=$(kubectl version -o json | jq -r '.serverVersion.gitVersion')
  [[ "$K3S_VERSION" == *+k3s* ]] || die "Not a k3s cluster: $K3S_VERSION"
  # An agent also reaches the API server by the addresses the server gives for itself.
  kubectl -n default get endpointslices -l kubernetes.io/service-name=kubernetes -o json >"$TMP/slices"
  kubectl get nodes -l node-role.kubernetes.io/control-plane -o json >"$TMP/control"
  NAT_J=$(jq -cn --slurpfile a "$TMP/slices" --slurpfile b "$TMP/control" '
    [$a[0].items[].endpoints[].addresses[], ($b[0].items[].status.addresses[] | select(.type == "InternalIP") | .address)] | map(select(test("^[0-9.]+$"))) | unique')
  [[ "$NAT_J" != "[]" ]] || die "The cluster does not tell where its API server is"
  # Pod traffic must reach this server through the tunnel: a rented server has no other way to it.
  jq -e --arg a "${GATE_ADDRESS:-${GATE_SUBNET%.0/24}.1}" 'any(.items[]; .metadata.annotations["flannel.alpha.coreos.com/public-ip"] == $a)' "$TMP/control" >/dev/null ||
    die "The server's flannel address is not its gate address: set flannel-iface to the gate's interface in its k3s settings first (docs/CI-POOL.md)"
}
check_cluster() {
  provision::require_tools kubectl jq curl
  provision::validate_kubectl_context "$ENV_NAME" || die "kubectl points at another cluster"
  # Without this policy a stolen join token brings in a node that is not in quarantine.
  kubectl get validatingadmissionpolicybinding infra-skills-node-registration -o json 2>/dev/null | jq -e '.spec.validationActions | index("Deny") != null' >/dev/null ||
    die "The cluster lets nodes in without quarantine: run tools/k3s/tenant-admission.sh $ENV_NAME first"
  cluster_facts
}

# --- the server that runs k3s and the gate ----------------------------------------------------------------------------
SUDO=""
set_ssh() {
  [[ "$SSH_HOST" =~ ^[A-Za-z0-9._:-]+$ ]] || die "No address for the server: EXTERNAL_IP in env.properties, or --ssh-host"
  [[ "$SSH_USER" =~ ^[a-z_][a-z0-9_-]{0,31}$ ]] || die "Not a login name: $SSH_USER"
  [[ -n "$SSH_KEY" ]] || SSH_KEY=$(provision::default_ssh_key_base) || die "No SSH key found; pass --ssh-key"
  [[ "$SSH_USER" == root ]] || SUDO="sudo -n "
}
on_host() { # <script>; stdin goes to it
  # shellcheck disable=SC2029  # SUDO is "" or "sudo -n " and is meant to expand here
  ssh -o BatchMode=yes -o StrictHostKeyChecking=accept-new -o ConnectTimeout=10 -i "$SSH_KEY" "$SSH_USER@$SSH_HOST" "${SUDO}bash -euc $(printf '%q' "$1")"
}
check_host() {
  local address missing iface="${GATE_IFACE:-gate0}"
  set_ssh
  on_host "for c in k3s awg jq curl sha256sum flock systemctl; do command -v \$c >/dev/null || { echo \"\$c is missing\" >&2; exit 1; }; done
    test -r /etc/infra-gate/gate.conf" </dev/null || die "$SSH_HOST is not ready: it needs k3s, a gate (tools/gate/gate.sh) and jq"
  on_host "awg show $iface allowed-ips" </dev/null >"$TMP/allowed" || die "The gate on $SSH_HOST does not run"
  missing=$(for address in $(jq -r '.[].address' <<<"$GROUPS_J"); do grep -q "[[:space:]]$address/32" "$TMP/allowed" || echo "$address"; done)
  [[ -z "$missing" ]] || die "The gate has no peer for $(tr '\n' ' ' <<<"$missing"): run the commands of \"peers\", then tools/gate/gate.sh $ENV_NAME up"
}
install_keeper() {
  local dir="$TMP/host"
  mkdir -p "$dir"
  render_config "$K3S_VERSION" "$NAT_J" >"$dir/config.json"
  render_units "$dir"
  cp "$SOURCES/keeper.sh" "$SOURCES/node-init.sh" "$dir/"
  provision::xtrace_off  # the token
  (umask 077; printf '%s\n' "$HCLOUD_TOKEN" >"$dir/hcloud-token")
  provision::xtrace_restore
  # shellcheck disable=SC2016  # expands on the server
  COPYFILE_DISABLE=1 tar -C "$dir" -cf - config.json hcloud-token keeper.sh node-init.sh infra-ci-keeper.service infra-ci-keeper.timer | on_host '
    umask 077
    d=$(mktemp -d); trap "rm -rf $d" EXIT
    tar -C "$d" --no-same-owner -xf -
    install -d -m 0700 /etc/infra-ci-keeper /var/lib/infra-ci-keeper
    install -d -m 0755 /usr/local/lib/infra-ci-keeper
    install -m 0600 "$d/config.json" "$d/hcloud-token" /etc/infra-ci-keeper/
    install -m 0755 "$d/keeper.sh" /usr/local/lib/infra-ci-keeper/
    install -m 0644 "$d/node-init.sh" /usr/local/lib/infra-ci-keeper/
    install -m 0644 "$d/infra-ci-keeper.service" "$d/infra-ci-keeper.timer" /etc/systemd/system/
    systemctl daemon-reload
    systemctl enable --now infra-ci-keeper.timer
    systemctl start infra-ci-keeper.service || { journalctl -u infra-ci-keeper.service -n 20 --no-pager -o cat >&2; exit 1; }' ||
    die "The keeper did not finish its first run on $SSH_HOST"
}

# --- commands ---------------------------------------------------------------------------------------------------------
do_peers() {
  load_settings
  echo "# Reserve the addresses of rented CI servers on the gate of $ENV_NAME. Nobody has the private keys of these"
  echo "# public keys: the keeper puts the servers' own keys on the running gate."
  jq -r '.[] | [.name, .address] | @tsv' <<<"$GROUPS_J" | while IFS=$'\t' read -r name address; do
    echo "tools/gate/gate.sh $ENV_NAME add-peer $name --role node --public-key $(openssl rand -base64 32) --address $address"
  done
}
apply_manifest() { # [--dry-run=server]
  render_manifest >"$TMP/manifest.json"
  kubectl apply --server-side --force-conflicts --field-manager=infra-skills-ci-autoscaler "$@" -f "$TMP/manifest.json"
}
do_check() {
  load_settings
  read_token
  check_cluster
  check_hetzner
  check_host
  render_config "$K3S_VERSION" "$NAT_J" >/dev/null
  # Objects inside a namespace that does not exist yet have no dry run.
  if kubectl get namespace "$NAMESPACE" >/dev/null 2>&1; then apply_manifest --dry-run=server; fi
}
write_token_secret() { provision::without_xtrace _write_token_secret; }
_write_token_secret() {
  jq -n --arg ns "$NAMESPACE" --arg name "$NAME-token" --rawfile t <(printf '%s' "$HCLOUD_TOKEN") '{apiVersion: "v1", kind: "Secret",
      metadata: {name: $name, namespace: $ns}, type: "Opaque", stringData: {token: $t}}' |
    kubectl apply --server-side --field-manager=infra-skills-ci-autoscaler -f - >/dev/null 2>&1 ||
    die "Could not write Secret $NAMESPACE/$NAME-token (kubectl's error is not shown, it can hold the token)"
}
do_up() {
  do_check >/dev/null
  ensure_firewall
  # The namespace first: the Secret goes in before the Deployment that reads it.
  render_manifest | jq '.items[0]' | kubectl apply --server-side --field-manager=infra-skills-ci-autoscaler -f - >/dev/null
  write_token_secret
  apply_manifest
  install_keeper
  log "Installed. At most $CI_BURST_SERVERS server(s) of $CI_BURST_TYPES, €$CI_BURST_MONTHLY_LIMIT per month"
}
do_down() {
  local id name
  [[ "$CONFIRM" == "$ENV_NAME" ]] || die "This deletes the rented servers of $ENV_NAME and fails the jobs on them. Confirm with: --confirm $ENV_NAME"
  load_settings
  read_token
  provision::validate_kubectl_context "$ENV_NAME" || die "kubectl points at another cluster"
  set_ssh
  # First what rents, then what it rented.
  on_host 'systemctl disable --now infra-ci-keeper.timer 2>/dev/null || true; systemctl stop infra-ci-keeper.service 2>/dev/null || true' </dev/null || die "Cannot stop the keeper on $SSH_HOST"
  kubectl delete namespace "$NAMESPACE" --ignore-not-found --wait=true
  kubectl delete clusterrole,clusterrolebinding "$NAME" --ignore-not-found
  while :; do
    api_ok GET "/servers?per_page=50&label_selector=infra-skills%2Fci-pool%3D$ENV_NAME"
    jq -r --arg env "$ENV_NAME" '.servers[] | select(.labels["infra-skills/ci-pool"] == $env) | [.id, .name] | @tsv' "$TMP/answer" >"$TMP/servers"
    [[ -s "$TMP/servers" ]] || break
    while IFS=$'\t' read -r id name; do
      api DELETE "/servers/$id"
      [[ "$HTTP" == 2?? || "$HTTP" == 404 ]] || die "Hetzner does not delete the server $name (HTTP $HTTP). It costs money until it is deleted"
      log "Deleted the server $name"
      kubectl delete node "$name" --ignore-not-found --wait=false
    done <"$TMP/servers"
    sleep "${CI_DOWN_SECONDS:-5}"
  done
  api_ok GET "/firewalls?name=$FIREWALL"
  id=$(jq -r '.firewalls[0].id // empty' "$TMP/answer")
  [[ -z "$id" ]] || { api DELETE "/firewalls/$id"; [[ "$HTTP" == 2?? ]] || err "The firewall $FIREWALL is still there (HTTP $HTTP); it costs nothing"; }
  on_host 'rm -rf /etc/infra-ci-keeper /usr/local/lib/infra-ci-keeper /var/lib/infra-ci-keeper/keys /var/lib/infra-ci-keeper/state.json
    rm -f /etc/systemd/system/infra-ci-keeper.service /etc/systemd/system/infra-ci-keeper.timer /var/lib/node_exporter/textfile/ci-pool.prom
    systemctl daemon-reload' </dev/null
  log "Gone. The cost ledger stays on the server in /var/lib/infra-ci-keeper; the gate's reserved peers stay too"
}

case "$COMMAND" in
  peers) do_peers ;;
  render) load_settings; render_manifest; render_config "<the cluster's>" '["<the API server>"]' ;;
  check) do_check ;;
  up) do_up ;;
  pause) set_ssh; on_host 'touch /etc/infra-ci-keeper/paused; systemctl start infra-ci-keeper.service' </dev/null; log "Paused. Servers that run stay, and cost money" ;;
  resume) set_ssh; on_host 'rm -f /etc/infra-ci-keeper/paused; systemctl start infra-ci-keeper.service' </dev/null; log "Running" ;;
  status) set_ssh; on_host '/usr/local/lib/infra-ci-keeper/keeper.sh status; journalctl -u infra-ci-keeper.service -n 10 --no-pager -o cat' </dev/null ;;
  down) do_down ;;
  *) usage ;;
esac
