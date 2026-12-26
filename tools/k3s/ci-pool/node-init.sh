# The first start of a rented CI server (docs/CI-POOL.md). keeper.sh puts "#!/bin/bash" and the values in front of
# this text and gives the whole to the autoscaler as the server's user data:
#   ENV_NAME GROUP ADDRESS GATE_SERVER GATE_ENDPOINT GATE_PUBLIC_KEY GATE_PARAMS GATE_MTU PRIVATE_KEY JOIN_TOKEN
#   K3S_VERSION NAT_IPS AWG_GO_URL AWG_GO_SHA256 AWG_URL AWG_SHA256
# It brings up the tunnel to the gate and joins the cluster as an agent, quarantined: the keeper lifts the quarantine
# when it has recognised the server. A step that fails leaves the server without a node, and it is deleted.
# shellcheck shell=bash disable=SC2154
set -euo pipefail
umask 077
IFACE=gatep0
ROOT="${CI_ROOT:-}" # a prefix for the paths written here; only the tests set it
ETC="$ROOT/etc/infra-ci"
BIN="$ROOT/usr/local/bin"
UNITS="$ROOT/etc/systemd/system"
K3S_ETC="$ROOT/etc/rancher/k3s"
mkdir -p "$ETC" "$BIN" "$UNITS" "$K3S_ETC"

SERVER_ID=$(curl -fsS --retry 10 --retry-delay 2 --max-time 10 http://169.254.169.254/hetzner/v1/metadata/instance-id)
[[ "$SERVER_ID" =~ ^[0-9]+$ ]] || { echo "No server id from the metadata service" >&2; exit 1; }

fetch() { # <url> <sha256> <path>
  curl -fsSL --retry 5 --retry-delay 2 --max-time 120 -o "$3.new" "$1"
  echo "$2  $3.new" | sha256sum -c - >/dev/null || { echo "Wrong checksum: $1" >&2; exit 1; }
  chmod 0755 "$3.new"
  mv "$3.new" "$3"
}
fetch "$AWG_GO_URL" "$AWG_GO_SHA256" "$BIN/amneziawg-go"
fetch "$AWG_URL" "$AWG_SHA256" "$BIN/awg"

cat >"$ETC/gate.conf" <<CONF
[Interface]
PrivateKey = ${PRIVATE_KEY}
${GATE_PARAMS}

[Peer]
PublicKey = ${GATE_PUBLIC_KEY}
Endpoint = ${GATE_ENDPOINT}
AllowedIPs = ${GATE_SERVER}/32
PersistentKeepalive = 25
CONF

rule() { # <table> <chain> <rule...>: a line that adds the rule when it is not there
  local table="$1" chain="$2"
  shift 2
  echo "iptables -w -t $table -C $chain $* 2>/dev/null || iptables -w -t $table -I $chain $*"
}
{
  echo '#!/bin/bash'
  echo 'set -euo pipefail'
  echo "awg setconf $IFACE /etc/infra-ci/gate.conf"
  echo "ip -4 address replace $ADDRESS/32 dev $IFACE"
  echo "ip link set dev $IFACE mtu $GATE_MTU up"
  echo "ip -4 route replace $GATE_SERVER/32 dev $IFACE"
  # The API server also goes by addresses that only its own networks reach; here they all mean the gate.
  for ip in $NAT_IPS; do
    rule nat OUTPUT -d "$ip/32" -p tcp --dport 6443 -j DNAT --to-destination "$GATE_SERVER:6443"
    rule nat PREROUTING -d "$ip/32" -p tcp --dport 6443 -j DNAT --to-destination "$GATE_SERVER:6443"
  done
  rule nat POSTROUTING -o "$IFACE" -p tcp --dport 6443 -j MASQUERADE
  # The metadata service holds this text, keys included. A pod must not read it, whatever its network policy says.
  rule raw PREROUTING -d 169.254.169.254/32 -j DROP
} >"$ETC/gate-up"
chmod 0700 "$ETC/gate-up"

cat >"$UNITS/infra-ci-gate.service" <<UNIT
[Unit]
Description=Tunnel to the cluster's gate
After=network-online.target
Wants=network-online.target
Before=k3s-agent.service

[Service]
Type=simple
Environment=LOG_LEVEL=error
ExecStartPre=-/sbin/modprobe tun
ExecStart=/usr/local/bin/amneziawg-go -f ${IFACE}
ExecStartPost=/bin/bash -c 'for i in {1..20}; do if [ -e /sys/class/net/${IFACE} ]; then exec /etc/infra-ci/gate-up; fi; sleep 0.5; done; exit 1'
Restart=always
RestartSec=2

[Install]
WantedBy=multi-user.target
UNIT
systemctl daemon-reload
systemctl enable --now infra-ci-gate.service

cat >"$K3S_ETC/config.yaml" <<CONF
server: "https://${GATE_SERVER}:6443"
token: "${JOIN_TOKEN}"
node-name: "$(hostname)"
node-ip: "${ADDRESS}"
flannel-iface: "${IFACE}"
node-label:
  - "infra-skills/ci-pool=${ENV_NAME}"
  - "hcloud/node-group=${GROUP}"
node-taint:
  - "infra-skills/quarantine=true:NoExecute"
  - "infra-skills/ci-pool=${ENV_NAME}:NoSchedule"
kubelet-arg:
  - "provider-id=hcloud://${SERVER_ID}"
CONF

# Any answer will do: it shows that the tunnel carries traffic to the API server.
tries=0
until curl -sk --max-time 5 -o /dev/null "https://${GATE_SERVER}:6443/ping"; do
  tries=$((tries + 1))
  ((tries < 60)) || { echo "The API server does not answer through the gate" >&2; exit 1; }
  sleep "${CI_RETRY_SECONDS:-2}"
done
# The installer checks the k3s binary against the checksum of its release.
curl -fsSL --retry 5 --max-time 60 -o "$ETC/install-k3s" https://get.k3s.io
INSTALL_K3S_VERSION="$K3S_VERSION" INSTALL_K3S_EXEC=agent sh "$ETC/install-k3s"
