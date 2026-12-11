#!/usr/bin/env python3
"""
GPU worker control daemon — lets the in-cluster gpu-status app join/leave/shutdown
the on-demand GPU worker over the tailnet, WITHOUT SSH (the box runs Tailscale SSH in
interactive "check" mode, which a headless caller can't satisfy). Bound to the
Tailscale interface and gated by a bearer token shared with the cluster Secret.

Runs as root via systemd (needs systemctl / k3s-killall / poweroff). Dependency-free.

  GET  /healthz            -> {"ok": true, "agent": "<active|inactive|...>"}
  POST /join               -> systemctl enable --now k3s-agent
  POST /leave              -> systemctl disable --now k3s-agent ; k3s-killall.sh
  POST /shutdown           -> leave actions, then systemctl poweroff
Auth: Authorization: Bearer <token from /etc/gpu-controld/token>.

A POST answers 200 with "ok": true only when every step that counts exited 0, and 500 with
"ok": false and the failing steps in "failed" otherwise; "results" has one record per step
(cmd, rc, out, err). For /shutdown the poweroff step counts: 200 means "systemctl poweroff"
exited 0, i.e. the poweroff job was queued. When the teardown kills this daemon before it can
reply, the caller gets no reply at all and must treat the outcome as unknown (INFRA-248).
"""
import json, os, time, hmac, socket, subprocess, fcntl, struct
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

TOKEN_FILE = "/etc/gpu-controld/token"
PORT = int(os.environ.get("GPU_CONTROLD_PORT", "9696"))
# Master Tailscale IP, for re-asserting the Harbor :443 bypass after a (re)join.
MASTER_IP = os.environ.get("GPU_MASTER_IP", "")

def _sh(cmd, timeout=180):
    try:
        r = subprocess.run(cmd, capture_output=True, text=True, timeout=timeout)
        return {"cmd": " ".join(cmd) if isinstance(cmd, list) else cmd,
                "rc": r.returncode, "out": (r.stdout or "")[-800:], "err": (r.stderr or "")[-800:]}
    except Exception as e:
        return {"cmd": " ".join(cmd) if isinstance(cmd, list) else cmd, "rc": 1, "err": str(e)}

def _fix_harbor_bypass():
    # Registry pulls resolve Harbor to MASTER_IP (= Traefik's LoadBalancer IP). While joined,
    # kube-proxy DNATs :443→that IP into the Traefik pod over VXLAN-over-Tailscale, whose
    # ~1228B path MTU drops large TLS flights → image pulls hang ("TLS handshake timeout").
    # A RETURN before KUBE-SERVICES sends them to the master's host Traefik (single-encap).
    # kube-proxy re-prepends its OUTPUT jump on every agent (re)start, so re-assert ours on top.
    if not MASTER_IP:
        return {"cmd": "harbor-bypass", "skipped": "GPU_MASTER_IP unset"}
    return _sh(["bash", "-c",
                f"for i in 1 2 3; do iptables -t nat -D OUTPUT -d {MASTER_IP}/32 -p tcp --dport 443 -j RETURN 2>/dev/null || break; done; "
                f"iptables -t nat -I OUTPUT 1 -d {MASTER_IP}/32 -p tcp --dport 443 -j RETURN"])

def act_join():
    res = [_sh(["systemctl", "enable", "--now", "k3s-agent"])]
    time.sleep(8)  # let kube-proxy place its OUTPUT jump, then put our bypass above it
    res.append(_fix_harbor_bypass())
    return res

def act_leave():
    return [_sh(["systemctl", "disable", "--now", "k3s-agent"]),
            _sh(["/usr/local/bin/k3s-killall.sh"])]

def act_shutdown():
    return act_leave() + [_sh(["systemctl", "poweroff"], timeout=20)]

HANDLERS = {"join": act_join, "leave": act_leave, "shutdown": act_shutdown}

def _token():
    with open(TOKEN_FILE) as f:
        return f.read().strip()

def _tailscale_ip():
    """tailscale0's IPv4 address, or None while it has none.

    There is deliberately no fallback to 0.0.0.0: the daemon speaks plain HTTP, so on any other
    interface the bearer token crosses the home LAN in cleartext (INFRA-272). After a boot the
    unit can start before tailscale0 has its address (it waits for tailscaled.service, which is
    "started" before it is connected); the caller then exits and systemd retries.

    The socket must stay referenced while the ioctl runs. `socket.socket(...).fileno()` closes
    the throwaway socket as soon as fileno() returns, so the ioctl always failed with EBADF and
    the old fallback bound 0.0.0.0 on every start."""
    try:
        with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as sock:
            ifreq = fcntl.ioctl(sock.fileno(), 0x8915,  # SIOCGIFADDR
                                struct.pack('256s', b'tailscale0'))
        return socket.inet_ntoa(ifreq[20:24])
    except OSError:
        return None

def _agent_state():
    r = subprocess.run(["systemctl", "is-active", "k3s-agent"], capture_output=True, text=True)
    return r.stdout.strip() or "unknown"

def _failed(r):
    # Every step must exit 0, poweroff included: until INFRA-248 a failed poweroff still gave
    # 200 "ok": true, and the gpu-status app deleted the node of a box that stayed on. Only
    # k3s-killall.sh is exempt: it kills the agent's processes and containers and its exit code
    # does not say whether the agent is down (the disable step before it does).
    if "skipped" in r:
        return False
    return r.get("rc", 1) != 0 and r.get("cmd") != "/usr/local/bin/k3s-killall.sh"

class H(BaseHTTPRequestHandler):
    def log_message(self, *a):
        pass

    def _send(self, code, obj):
        b = json.dumps(obj).encode()
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(b)))
        self.end_headers()
        self.wfile.write(b)

    def _authed(self):
        got = self.headers.get("Authorization", "")
        want = "Bearer " + _token()
        return len(got) == len(want) and hmac.compare_digest(got, want)

    def do_GET(self):
        if self.path == "/healthz":
            return self._send(200, {"ok": True, "agent": _agent_state()})
        self._send(404, {"error": "not found"})

    def do_POST(self):
        if not self._authed():
            return self._send(401, {"error": "unauthorized"})
        action = self.path.strip("/")
        if action not in HANDLERS:
            return self._send(404, {"error": "unknown action", "valid": list(HANDLERS)})
        results = HANDLERS[action]()
        failed = [r.get("cmd", "?") for r in results if _failed(r)]
        ok = not failed
        self._send(200 if ok else 500, {"action": action, "ok": ok, "failed": failed,
                                        "agent": _agent_state(), "results": results})

if __name__ == "__main__":
    import sys
    bind = _tailscale_ip()
    if bind is None:
        # Exit non-zero: Restart=always brings the daemon back in a few seconds, by which time
        # Tailscale is usually up. Never listen anywhere else in the meantime.
        sys.exit("tailscale0 has no IPv4 address yet; not listening anywhere else (INFRA-272)")
    ThreadingHTTPServer((bind, PORT), H).serve_forever()
