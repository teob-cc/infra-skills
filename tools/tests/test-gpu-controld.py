#!/usr/bin/env python3
"""Offline checks of the GPU worker control daemon's acknowledgment; never runs a real step.

Loads tools/k3s/gpu-controld/controld.py, stubs subprocess.run, and drives its real handler on
loopback. Run with `python3 -I tools/tests/test-gpu-controld.py`. INFRA-248.
"""
import http.client
import importlib.util
import json
import subprocess
import threading
import types
import unittest
from pathlib import Path
from unittest import mock

SOURCE = Path(__file__).resolve().parents[1] / "k3s/gpu-controld/controld.py"
TOKEN = "test-token"


def load():
    spec = importlib.util.spec_from_file_location("controld", SOURCE)
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


class ControldTests(unittest.TestCase):
    def setUp(self):
        self.d = load()
        self.d._token = lambda: TOKEN
        self.d.time = types.SimpleNamespace(sleep=lambda s: None)  # join waits 8 s
        self.rc = {}  # cmd -> exit code, or an exception to raise
        self.ran = []

        def run(cmd, **kw):
            line = " ".join(cmd)
            self.ran.append(line)
            got = self.rc.get(line, 0)
            if isinstance(got, BaseException):
                raise got
            out = "inactive\n" if line == "systemctl is-active k3s-agent" else ""
            return subprocess.CompletedProcess(cmd, got, out, "")

        patcher = mock.patch.object(self.d.subprocess, "run", run)
        patcher.start()
        self.addCleanup(patcher.stop)
        self.srv = self.d.ThreadingHTTPServer(("127.0.0.1", 0), self.d.H)
        threading.Thread(target=self.srv.serve_forever, daemon=True).start()
        self.addCleanup(self.srv.server_close)
        self.addCleanup(self.srv.shutdown)

    def post(self, action, token=TOKEN):
        c = http.client.HTTPConnection("127.0.0.1", self.srv.server_address[1], timeout=10)
        c.request("POST", "/" + action, body=b"", headers={"Authorization": "Bearer " + token})
        r = c.getresponse()
        out = (r.status, json.loads(r.read()))
        c.close()
        return out

    def test_shutdown_all_steps_ok_is_200(self):
        status, body = self.post("shutdown")
        self.assertEqual(status, 200)
        self.assertIs(body["ok"], True)
        self.assertEqual(body["failed"], [])
        steps = {r["cmd"]: r["rc"] for r in body["results"]}
        self.assertEqual(steps["systemctl poweroff"], 0)
        self.assertIn("systemctl poweroff", self.ran)

    def test_shutdown_failed_poweroff_is_500(self):
        # The case of c17563: both Leave steps fine, poweroff exits 1.
        self.rc["systemctl poweroff"] = 1
        status, body = self.post("shutdown")
        self.assertEqual(status, 500)
        self.assertIs(body["ok"], False)
        self.assertEqual(body["failed"], ["systemctl poweroff"])

    def test_shutdown_poweroff_timeout_is_500(self):
        self.rc["systemctl poweroff"] = subprocess.TimeoutExpired(["systemctl", "poweroff"], 20)
        status, body = self.post("shutdown")
        self.assertEqual(status, 500)
        self.assertEqual(body["failed"], ["systemctl poweroff"])

    def test_shutdown_poweroff_killed_by_signal_is_500(self):
        self.rc["systemctl poweroff"] = -15
        self.assertEqual(self.post("shutdown")[0], 500)

    def test_killall_exit_code_does_not_fail(self):
        self.rc["/usr/local/bin/k3s-killall.sh"] = 1
        for action in ("leave", "shutdown"):
            with self.subTest(action=action):
                status, body = self.post(action)
                self.assertEqual(status, 200)
                self.assertIs(body["ok"], True)

    def test_failed_disable_is_500(self):
        self.rc["systemctl disable --now k3s-agent"] = 1
        for action in ("leave", "shutdown"):
            with self.subTest(action=action):
                status, body = self.post(action)
                self.assertEqual(status, 500)
                self.assertIn("systemctl disable --now k3s-agent", body["failed"])

    def test_join_ok_with_bypass_skipped(self):
        self.d.MASTER_IP = ""
        status, body = self.post("join")
        self.assertEqual(status, 200)
        self.assertIs(body["ok"], True)

    def test_join_failed_start_is_500(self):
        self.rc["systemctl enable --now k3s-agent"] = 1
        self.assertEqual(self.post("join")[0], 500)

    def test_unauthorized_runs_nothing(self):
        status, _ = self.post("shutdown", token="wrong-token")
        self.assertEqual(status, 401)
        self.assertEqual(self.ran, [])

    def test_unknown_action_is_404(self):
        self.assertEqual(self.post("reboot")[0], 404)
        self.assertEqual(self.ran, [])


if __name__ == "__main__":
    unittest.main()
