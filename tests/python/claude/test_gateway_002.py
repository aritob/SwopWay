import asyncio
import json
import multiprocessing
import os
import sys
import subprocess
import shutil
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

import httpx
import yaml
from fastapi.testclient import TestClient

from gateway.claude import runner as gateway
from gateway.claude import config_store as db
from gateway.claude.config import ConfigError
from gateway.claude.secrets import SecretError, read_dpapi_store, write_dpapi_store
from gateway.claude.ui_bridge import SettingsActions, handle_request
from gateway.claude import secrets_cli


def replace_key(path, version, alias, ready, go, results):
    ready.put(True)
    go.wait(15)
    try:
        if alias:
            db.update_keys(path, version, alias=alias, key="replacement")
        else:
            db.update_keys(path, version, master="replacement")
        results.put("saved")
    except ConfigError:
        results.put("conflict")


def switch(path):
    db.upsert_model(path, "claude-a", original_alias="claude-a", api_base="https://new.example",
                    upstream_model="new", timeout_seconds=60, rename_key="replacement")


def interrupt(path, committed):
    replace = os.replace

    def crash(source, target):
        if target == path:
            if committed:
                replace(source, target)
            os._exit(42)
        replace(source, target)

    with patch.object(os, "replace", crash):
        switch(path)


def pause_switch(path, ready, resume):
    replace = os.replace

    def pause(source, target):
        if target == path:
            ready.set()
            if not resume.wait(15):
                raise TimeoutError
        replace(source, target)

    with patch.object(os, "replace", pause):
        switch(path)


class GatewayTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.path = Path(temp.name).resolve() / "config.yaml"
        self.store = self.path.with_suffix(".dpapi")
        self.journal = self.path.with_suffix(".dpapi.pending")
        self.names = ["claude-a", "claude-b", "claude-c"]
        self.config = {
            "version": 1,
            "server": {"host": "127.0.0.1", "port": 4100, "default_anthropic_version": "2023-06-01"},
            "secrets": {"backend": "dpapi", "file": str(self.store)},
            "models": {a: {"upstream_model": a, "api_base": f"https://{a}.example/Base",
                           "timeout_seconds": 30} for a in self.names},
        }
        self.path.write_text(yaml.safe_dump(self.config), encoding="utf8")
        self.payload = {
            "master_key": "local",
            "providers": {a: "fixture-" + a for a in self.names},
            "provider_endpoints": {a: m["api_base"] for a, m in self.config["models"].items()},
        }
        write_dpapi_store(self.store, self.payload)

    def start(self, check=False, expected=0):
        args = ["gateway", "--config", str(self.path), "--runtime-file", str(self.path.parent / "claude-runtime.json")]
        args += ["--check"] if check else []
        with patch.object(sys, "argv", args), patch.object(gateway, "configure_logging"), \
                patch.object(gateway, "GatewayInstanceLock"), patch.object(gateway.uvicorn, "Server") as server:
            self.assertEqual(gateway.main(), expected)
            if expected or check:
                server.assert_not_called()
            else:
                server.return_value.run.assert_called_once_with()
                return server.call_args.args[0].app

    def test_degraded(self):
        for bad in self.names:
            with self.subTest(bad=bad):
                key = self.payload["providers"].pop(bad)
                write_dpapi_store(self.store, self.payload)
                self.start(check=True, expected=2)
                app = self.start()
                good = [a for a in self.names if a != bad]
                seen = []

                def upstream(request):
                    name = request.url.host.split(".")[0]
                    self.assertIn(name, good)
                    self.assertEqual(request.headers["x-api-key"], "fixture-" + name)
                    seen.append(name)
                    if request.url.path.endswith("count_tokens"):
                        return httpx.Response(200, json={"input_tokens": 3})
                    if json.loads(request.content).get("stream"):
                        return httpx.Response(200, content=b"data: done\n\n")
                    return httpx.Response(200, json={"content": [
                        {"type": "tool_use", "id": "t", "name": "demo", "input": {}}]})

                mock = httpx.AsyncClient(transport=httpx.MockTransport(upstream))
                with TestClient(app) as client:
                    app.state.client = mock
                    health = client.get("/health/readiness").json()
                    self.assertEqual(health, dict(status="degraded", gateway="thin", models=3,
                                                  available=2, unavailable=1))
                    base = "/v1/messages"
                    self.assertEqual(client.post(base, json={"model": bad}).status_code, 401)
                    client.headers["x-api-key"] = "local"
                    self.assertEqual([m["id"] for m in client.get("/v1/models").json()["data"]], good)
                    self.assertEqual(client.post(base, json={"model": "unknown"}).status_code, 400)
                    for name in [bad] + good:
                        for suffix, stream in [("", False), ("", True), ("/count_tokens", False)]:
                            data = {"model": name, "stream": stream, "messages": [{"role": "user", "content": "Q"}]}
                            result = client.post(base + suffix, json=data)
                            self.assertEqual(result.status_code, 503 if name == bad else 200)
                            if name == bad:
                                self.assertFalse(seen)
                            elif stream:
                                self.assertIn("done", result.text)
                            elif not suffix:
                                data["messages"].extend([
                                    {"role": "assistant", "content": result.json()["content"]},
                                    {"role": "user", "content": [{"type": "tool_result",
                                     "tool_use_id": "t", "content": "OK"}]}])
                                self.assertEqual(client.post(base, json=data).status_code, 200)
                    self.assertEqual(seen, [good[0]] * 4 + [good[1]] * 4)
                asyncio.run(mock.aclose())
                self.payload["providers"][bad] = key
                db.update_keys(self.path, db.snapshot(self.path).version, alias=bad, key=key)
                self.start(check=True)
                with TestClient(self.start()) as client:
                    self.assertEqual(client.get("/health/readiness").json()["status"], "healthy")

    def test_global_failures(self):
        for changes in ({"master_key": " "}, {"providers": []}, {"providers": {}},
                        {"provider_endpoints": None}, {"provider_endpoints": {}}):
            write_dpapi_store(self.store, {**self.payload, **changes})
            self.start(expected=2)
        self.store.write_bytes(b"invalid")
        self.start(expected=2)

    def test_concurrent_writers(self):
        for other in ("claude-a", "claude-b", None):
            write_dpapi_store(self.store, self.payload)
            version = db.snapshot(self.path).version
            ready, go, results = multiprocessing.Queue(), multiprocessing.Event(), multiprocessing.Queue()
            workers = [multiprocessing.Process(target=replace_key,
                       args=(self.path, version, name, ready, go, results)) for name in ("claude-a", other)]
            for worker in workers:
                worker.start()
            for worker in workers:
                ready.get(timeout=20)
            go.set()
            for worker in workers:
                worker.join(20)
                self.assertEqual(worker.exitcode, 0)
            self.assertEqual(sorted(results.get(timeout=3) for _ in workers), ["conflict", "saved"])

    def test_interrupt(self):
        for committed in (False, True):
            worker = multiprocessing.Process(target=interrupt, args=(self.path, committed))
            worker.start()
            worker.join(20)
            self.assertEqual(worker.exitcode, 42)
            self.assertNotIn(b"replacement", self.journal.read_bytes())
            self.start(check=True, expected=2)
            self.assertTrue(self.journal.exists())
            self.start()
            for _ in range(2):
                state = db.snapshot(self.path, readonly=False)
                self.assertEqual(state.key("claude-a"), "replacement" if committed else "fixture-claude-a")
                self.assertEqual(state.config.model_aliases, tuple(self.names))
                self.assertEqual(state.payload["master_key"], "local")
                self.assertEqual(state.key("claude-b"), "fixture-claude-b")
                self.assertFalse(self.journal.exists())

    def test_external_change(self):
        unlink = Path.unlink

        def fail_cleanup(path, **kwargs):
            if path == self.journal:
                raise OSError
            return unlink(path, **kwargs)

        with patch.object(Path, "unlink", fail_cleanup):
            with self.assertRaises(db.ModelKeyError) as error:
                switch(self.path)
        self.assertTrue(error.exception.config_written)
        self.assertTrue(self.journal.exists())
        self.path.write_bytes(self.path.read_bytes() + b"\n")
        self.start(expected=2)
        self.assertTrue(self.journal.exists())
        self.journal.write_bytes(b"corrupt")
        self.start(expected=2)
        self.assertEqual(self.journal.read_bytes(), b"corrupt")

    def test_legacy_cli_and_backup(self):
        del self.payload["provider_endpoints"]
        write_dpapi_store(self.store, self.payload)
        before = self.store.read_bytes()
        state = db.snapshot(self.path)
        self.assertEqual(state.pending(), self.names)
        self.path.write_bytes(self.path.read_bytes() + b"\n")
        with self.assertRaises(ConfigError):
            db.update_keys(self.path, state.version, confirm=True)
        with patch.object(sys, "argv", ["cli", "--config", str(self.path), "confirm"]), \
                patch("builtins.input", return_value="YES"):
            self.assertEqual(secrets_cli.main(), 0)
            self.assertEqual(secrets_cli.main(), 0)
        self.start(check=True)
        backup, = self.store.parent.glob("*.bak")
        self.assertEqual(backup.read_bytes(), before)
        self.store.write_bytes(backup.read_bytes())
        self.assertEqual(read_dpapi_store(self.store), self.payload)

    def test_endpoint_change(self):
        alias = self.names[0]
        original = self.path.read_bytes(), self.store.read_bytes()
        for endpoint in ("https://new.example", "https://claude-a.example:444/Base",
                         "https://claude-a.example/base"):
            for target in (alias, "claude-new"):
                with self.assertRaises(SecretError):
                    db.upsert_model(self.path, target, original_alias=alias, api_base=endpoint,
                                    upstream_model="new", timeout_seconds=31)
                self.assertEqual((self.path.read_bytes(), self.store.read_bytes()), original)
        self.config["models"][alias]["api_base"] = endpoint
        self.path.write_text(yaml.safe_dump(self.config), encoding="utf8")
        with patch("gateway.claude.ui_bridge.httpx.Client") as client:
            reply = handle_request(json.dumps(dict(protocol=1, action="test_provider", args=dict(alias=alias))),
                                   SettingsActions(self.path))
            self.assertFalse(reply["ok"])
            client.assert_not_called()
        self.start(check=True, expected=2)

    def test_snapshot_during_commit(self):
        old = db.snapshot(self.path)
        ready, resume = multiprocessing.Event(), multiprocessing.Event()
        writer = multiprocessing.Process(target=pause_switch, args=(self.path, ready, resume))
        writer.start()
        try:
            self.assertTrue(ready.wait(20))
            with patch.object(db, "LOCK_TIMEOUT_MS", 100):
                with self.assertRaisesRegex(SecretError, "繁忙"):
                    db.snapshot(self.path)
                with patch("gateway.claude.ui_bridge.httpx.Client") as client:
                    with self.assertRaises(SecretError):
                        SettingsActions(self.path).test_provider({"alias": "claude-a"})
                    client.assert_not_called()
        finally:
            resume.set()
            writer.join(20)
        self.assertEqual(writer.exitcode, 0)
        current = db.snapshot(self.path)
        for state, host, key in ((old, "claude-a.example", "fixture-claude-a"),
                                 (current, "new.example", "replacement")):
            alias = "claude-a"
            request = httpx.Request("POST", state.config.provider(alias).api_base,
                                    headers={"x-api-key": state.key(alias)})
            self.assertEqual((request.url.host, request.headers["x-api-key"]), (host, key))

    def test_bridge_process_and_restore(self):
        root = self.path.parent
        shutil.copytree("src/gateway", root / "gateway", ignore=shutil.ignore_patterns("__pycache__"))
        (root / "config").mkdir()
        config = root / "config" / "config.thin.yaml"
        shutil.copy2(self.path, config)
        original = config.read_bytes(), self.store.read_bytes()

        def call(action, **args):
            local = root / "local"
            local.mkdir(exist_ok=True)
            process = subprocess.run([sys.executable, "-B", "-m", "gateway", "claude-bridge", "--config", str(config)],
                                     cwd=root, input=json.dumps(dict(protocol=1, action=action, args=args)),
                                     env={**os.environ, "LOCALAPPDATA": str(local)},
                                     capture_output=True, text=True, encoding="utf8", timeout=15)
            self.assertEqual(process.returncode, 0)
            self.assertNotIn("fixture-", process.stdout + process.stderr)
            reply = json.loads(process.stdout)
            self.assertTrue(reply["ok"], reply)
            return reply["data"]

        version = call("list")["version"]
        call("save_model", version=version, alias="claude-d", upstream_model="four",
             api_base="https://d.example", timeout_seconds="30", api_key="fixture-four")
        self.assertEqual(db.snapshot(config).key("claude-d"), "fixture-four")
        config.write_bytes(original[0])
        self.store.write_bytes(original[1])
        self.assertEqual([m["alias"] for m in call("list")["models"]], self.names)
        self.assertEqual(db.snapshot(config).original, self.payload)

    def test_second_replace_and_verification_faults(self):
        replace = os.replace

        def fail_store(source, target):
            if target == self.store:
                raise OSError
            replace(source, target)

        with patch.object(os, "replace", fail_store), self.assertRaises(db.ModelKeyError):
            switch(self.path)
        self.assertFalse(self.journal.exists())
        self.assertEqual(db.snapshot(self.path).original, self.payload)

        def fail_verify(path):
            if path == self.store and self.journal.exists() and b"new.example" in self.path.read_bytes():
                raise SecretError
            return read_dpapi_store(path)

        with patch.object(db, "read_dpapi_store", fail_verify), self.assertRaises(db.ModelKeyError) as raised:
            switch(self.path)
        self.assertTrue(raised.exception.config_written)
        self.assertTrue(self.journal.exists())
        self.assertEqual(db.snapshot(self.path, readonly=False).key("claude-a"), "replacement")

    def test_cli_set_delete_master(self):
        def run(*args, answers=()):
            with patch.object(sys, "argv", ["cli", "--config", str(self.path), *args]), \
                    patch.object(secrets_cli.getpass, "getpass", side_effect=answers):
                self.assertEqual(secrets_cli.main(), 0)

        run("set-provider", "--alias", "claude-a", "--delete")
        state = db.snapshot(self.path)
        for field in ("providers", "provider_endpoints"):
            self.assertNotIn("claude-a", state.payload[field])
        run("set-provider", "--alias", "claude-a", answers=["fixture-next"])
        run("set-master", answers=["local next"] * 2)
        state = db.snapshot(self.path)
        self.assertEqual(state.key("claude-a"), "fixture-next")
        self.assertEqual(state.payload["master_key"], "local next")

    def test_offline_repair_and_stale_review(self):
        del self.payload["provider_endpoints"]
        write_dpapi_store(self.store, self.payload)
        actions = SettingsActions(self.path)
        info = actions.list_models({})
        self.assertTrue(all(m["pending"] and not m["has_key"] for m in info["models"]))
        with patch("gateway.claude.ui_bridge.httpx.Client") as client:
            with self.assertRaises(SecretError):
                actions.test_provider({"alias": "claude-b"})
            client.assert_not_called()
        db.update_keys(self.path, info["version"], master="new master")
        with self.assertRaises(ConfigError):
            actions.confirm({"version": info["version"]})
        actions.confirm({"version": actions.list_models({})["version"]})
        self.assertTrue(all(m["has_key"] for m in actions.list_models({})["models"]))
        self.start(check=True)

    def test_bad_local_credentials_and_restored_yaml(self):
        before = self.path.read_bytes()
        switch(self.path)
        self.path.write_bytes(before)
        self.start(check=True, expected=2)
        app = self.start()
        with TestClient(app) as client:
            with patch.object(app.state.client, "send") as send:
                for suffix, stream in (("", True), ("", False), ("/count_tokens", False)):
                    response = client.post("/v1/messages" + suffix, headers={"x-api-key": "local"},
                                           json={"model": "claude-a", "stream": stream})
                    self.assertEqual(response.status_code, 503)
                    self.assertEqual(response.json()["error"]["type"], "api_error")
                send.assert_not_called()
        self.payload["providers"]["claude-b"] = "invalid\n"
        write_dpapi_store(self.store, self.payload)
        self.start(check=True, expected=2)
        self.start()
        self.config["models"] = {"claude-b": self.config["models"]["claude-b"]}
        self.path.write_text(yaml.safe_dump(self.config), encoding="utf8")
        self.start(expected=2)

    def test_stale_edit_and_deleted_alias(self):
        db.delete_model(self.path, "claude-a")
        before = self.path.read_bytes(), self.store.read_bytes()
        for original, alias in (("claude-a", "claude-a"), ("claude-b", "claude-c"), ("", "claude-b")):
            with self.assertRaises(ConfigError):
                db.upsert_model(self.path, alias, original_alias=original, api_base="https://new.example",
                                upstream_model="new", rename_key="replacement", timeout_seconds=60)
            self.assertEqual((self.path.read_bytes(), self.store.read_bytes()), before)
        db.upsert_model(self.path, "claude-b", original_alias="claude-b",
                        api_base="https://CLAUDE-B.example:443/Base/", upstream_model="next", timeout_seconds=60)
        self.assertEqual(db.snapshot(self.path).key("claude-b"), "fixture-claude-b")
