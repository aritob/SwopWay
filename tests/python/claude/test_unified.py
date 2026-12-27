"""Integration checks use only temporary configuration and fictional credentials."""
import hashlib
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

import yaml

from gateway.claude import runner
from gateway.claude.secrets import write_dpapi_store
from gateway.codex.state import get_current_user_sid, get_process_start_ticks
from gateway.common.dpapi import protect_bytes, unprotect_bytes, protect_text, unprotect_text
from gateway.common.win32_lock import NamedMutex, current_user_sid, store_mutex_name


@unittest.skipUnless(sys.platform == "win32", "Windows integration")
class UnifiedTests(unittest.TestCase):
    def setUp(self):
        self.directory = tempfile.TemporaryDirectory()
        self.addCleanup(self.directory.cleanup)
        self.root = Path(self.directory.name)
        self.config = self.root / "config.yaml"
        self.store = self.root / "secrets.dpapi"
        self.config.write_text(yaml.safe_dump({
            "version": 1, "server": {"host": "127.0.0.1", "port": 4100,
                                     "default_anthropic_version": "2023-06-01"},
            "secrets": {"backend": "dpapi", "file": str(self.store)},
            "models": {"claude-fixture": {"upstream_model": "test", "api_base": "https://example.test",
                                           "timeout_seconds": 30}},
        }), encoding="utf-8")
        write_dpapi_store(self.store, {"master_key": "fixture-master", "providers": {"claude-fixture": "fixture-provider"},
                                       "provider_endpoints": {"claude-fixture": "https://example.test"}})

    def call(self, *args, input=None):
        local = self.root / "local"
        local.mkdir(exist_ok=True)
        return subprocess.run([sys.executable, "-B", "-m", "gateway", *args], input=input,
                              env={**os.environ, "LOCALAPPDATA": str(local)},
                              stdout=subprocess.PIPE, stderr=subprocess.PIPE, encoding="utf-8", timeout=20)

    def test_dpapi_bytes_description_and_text(self):
        blob = protect_bytes(b"fictional", "Lite Gateway thin secrets")
        self.assertEqual(unprotect_bytes(blob), b"fictional")
        self.assertEqual(unprotect_text(protect_text("fixture-中文")), "fixture-中文")
        with self.assertRaises(ValueError):
            unprotect_text("not base64!")

    def test_sid_and_lock_name_compatibility(self):
        sid = current_user_sid()
        self.assertEqual(sid, get_current_user_sid())
        name = "Global\\LiteGateway-" + hashlib.sha256((sid + os.path.normcase(str(self.store))).encode()).hexdigest()
        self.assertEqual(store_mutex_name(self.store), name)

    def test_instance_mutex_scoped_by_port(self):
        self.assertEqual(runner.instance_mutex_name(4100), "Local\\LiteGatewayThin")
        self.assertEqual(runner.instance_mutex_name(14100), "Local\\LiteGatewayThin-14100")
        first = runner.GatewayInstanceLock(14100)
        second = runner.GatewayInstanceLock(14100)
        self.addCleanup(first.release)
        self.addCleanup(second.release)
        self.assertTrue(first.acquire())
        self.assertFalse(second.acquire())
        first.release()
        self.assertTrue(second.acquire())

    def test_mutex_competes_across_processes(self):
        name = store_mutex_name(self.store)
        mutex = NamedMutex(name)
        self.addCleanup(mutex.close)
        self.assertTrue(mutex.acquire(1000))
        child = ("from gateway.common.win32_lock import NamedMutex; import sys; "
                 "m=NamedMutex(sys.argv[1]); ok=m.acquire(200); m.close(); print(ok)")
        p = subprocess.run([sys.executable, "-B", "-c", child, name], capture_output=True, text=True, timeout=10)
        self.assertEqual(p.returncode, 0, p.stderr)
        self.assertEqual(p.stdout.strip(), "False")

    def test_runtime_owns_cleanup(self):
        path = self.root / "runtime.json"
        info = runner.write_runtime(path, 14100, self.config)
        self.assertEqual(info["pid"], os.getpid())
        self.assertEqual(info["startTicks"], str(get_process_start_ticks()))
        self.assertEqual(json.loads(path.read_text())["port"], 14100)
        runner.remove_runtime(path, {**info, "startTicks": "0"})
        self.assertTrue(path.exists())
        runner.remove_runtime(path, info)
        self.assertFalse(path.exists())

    def test_cli_commands_and_bridge(self):
        for command in ("claude", "claude-bridge", "claude-secrets", "codex"):
            with self.subTest(command=command):
                self.assertEqual(self.call(command, "--help").returncode, 0)
        self.assertNotEqual(self.call("unknown").returncode, 0)
        self.assertNotEqual(self.call("codex", "--port", "0").returncode, 0)
        self.assertEqual(self.call("claude", "--config", str(self.config), "--check").returncode, 0)
        port = self.call("claude", "--config", str(self.config), "--print-port")
        self.assertEqual((port.returncode, port.stdout.strip()), (0, "4100"))
        p = self.call("claude-bridge", "--config", str(self.config),
                      input=json.dumps({"protocol": 1, "action": "list", "args": {}}) + "\n")
        self.assertEqual(p.returncode, 0, p.stderr)
        self.assertTrue(json.loads(p.stdout)["ok"])
        self.assertNotIn("fixture-provider", p.stdout + p.stderr)
