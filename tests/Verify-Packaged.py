"""Run both packaged gateways with temporary DPAPI stores and loopback ports."""
from __future__ import annotations

import json
import os
from pathlib import Path
import socket
import subprocess
import sys
import tempfile
import time

import httpx
import yaml

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "src"))
sys.path.insert(0, str(ROOT / "tests" / "python" / "codex"))
from gateway.claude.secrets import write_dpapi_store
from gateway.common.dpapi import unprotect_text
from gateway.codex.state import get_control_pipe_name
from test_state_control import CONTROL_TOKEN, LOCAL_TOKEN, make_doc, make_secure_doc

EXE = ROOT / "runtime" / "gateway" / "lite-gateway.exe"


def port():
    with socket.socket() as s:
        s.bind(("127.0.0.1", 0))
        return s.getsockname()[1]


def wait_ready(client, process, url, headers=None):
    until = time.monotonic() + 25
    while time.monotonic() < until:
        if process.poll() is not None:
            raise AssertionError(f"gateway exited early: {process.returncode}")
        try:
            response = client.get(url, headers=headers)
            if response.status_code == 200:
                return response
        except httpx.HTTPError:
            pass
        time.sleep(.15)
    raise AssertionError("gateway readiness timed out")


def run():
    if not EXE.is_file():
        raise AssertionError("packaged gateway missing; run build.ps1 first")
    test_root = ROOT / "build"
    test_root.mkdir(exist_ok=True)
    with tempfile.TemporaryDirectory(prefix="e2e-", dir=test_root) as temp:
        tmp = Path(temp)
        local = tmp / "local"
        local.mkdir()
        store = tmp / "claude.dpapi"
        config = tmp / "claude.yaml"
        claude_port, codex_port = port(), port()
        while claude_port in (4100, 4200):
            claude_port = port()
        while codex_port in (4100, 4200, claude_port):
            codex_port = port()
        models = {
            "claude-one": {"upstream_model": "one", "api_base": "https://one.example.test", "timeout_seconds": 30},
            "claude-legacy": {"upstream_model": "legacy", "api_base": "https://legacy.example.test", "timeout_seconds": 30},
        }
        config.write_text(yaml.safe_dump({"version": 1, "server": {"host": "127.0.0.1", "port": claude_port,
                          "default_anthropic_version": "2023-06-01"}, "secrets": {"backend": "dpapi", "file": str(store)},
                          "models": models}), encoding="utf-8")
        write_dpapi_store(store, {"master_key": "test-local-master", "providers": {"claude-one": "fixture-one",
                          "claude-legacy": "fixture-legacy"}, "provider_endpoints": {"claude-one": models["claude-one"]["api_base"]}})
        env = dict(os.environ, LOCALAPPDATA=str(local), CODEX_HOME=str(tmp / "codex-home"),
                   HTTP_PROXY="http://127.0.0.1:1", HTTPS_PROXY="http://127.0.0.1:1")

        def bridge(action, args):
            p = subprocess.run([str(EXE), "claude-bridge", "--config", str(config)], env=env,
                               input=json.dumps({"protocol": 1, "action": action, "args": args}) + "\n",
                               encoding="utf-8", capture_output=True, timeout=30)
            assert p.returncode == 0, (action, p.returncode)
            assert "fixture-legacy" not in p.stdout + p.stderr
            assert "test-local-master" not in p.stdout + p.stderr
            reply = json.loads(p.stdout)
            assert reply["ok"], (action, reply.get("error", {}).get("code"))
            return reply["data"]

        listing = bridge("list", {})
        assert listing["master_valid"]
        assert any(m["pending"] for m in listing["models"])
        bridge("confirm", {"version": listing["version"]})
        listing = bridge("list", {})
        bridge("save_model", {"version": listing["version"], "alias": "claude-added", "upstream_model": "added",
               "api_base": "https://added.example.test", "timeout_seconds": "30", "api_key": "fixture-added"})
        assert len(bridge("list", {})["models"]) == 3
        desktop_library = tmp / "desktop-library"
        location = {"library_dir": str(desktop_library)}
        assert bridge("get_mode", location)["mode"] == "official"
        created = bridge("switch_mode", {**location, "target_mode": "api"})
        assert created["created"] and bridge("get_mode", location)["mode"] == "api"
        entry_path = desktop_library / (created["entry_id"] + ".json")
        entry_before = entry_path.read_bytes()
        assert json.loads(entry_before)["inferenceGatewayApiKey"] == "test-local-master"
        assert bridge("switch_mode", {**location, "target_mode": "official"})["changed"]
        assert bridge("get_mode", location)["mode"] == "official" and entry_path.read_bytes() == entry_before
        assert bridge("switch_mode", {**location, "target_mode": "api"})["entry_id"] == created["entry_id"]
        assert entry_path.read_bytes() == entry_before
        assert bridge("get_desktop_sync", location)["status"] == "in_sync"
        edited = json.loads(entry_before)
        edited["inferenceGatewayApiKey"] = "fixture-obsolete"
        edited["fixtureUnknown"] = "preserve"
        entry_path.write_text(json.dumps(edited), encoding="utf-8")
        assert bridge("get_desktop_sync", location)["master_key_mismatch"]
        sync = bridge("sync_desktop_entry", {**location, "backup_dir": str(tmp / "desktop-backups")})
        assert sync["synced"] and Path(sync["backup_path"]).is_file()
        assert json.loads(entry_path.read_text(encoding="utf-8"))["fixtureUnknown"] == "preserve"
        assert bridge("get_desktop_sync", location)["status"] == "in_sync"
        print("PASS: packaged Claude desktop bridge creation, preservation and reuse", flush=True)
        check = subprocess.run([str(EXE), "claude", "--config", str(config), "--check"], env=env,
                               stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=30)
        assert check.returncode == 0
        print("PASS: packaged Claude bridge list/confirm/save and strict check", flush=True)

        state = tmp / "codex-state"
        state.mkdir()
        secure = make_secure_doc()
        (state / "secure.json").write_text(json.dumps(secure), encoding="utf-8")
        (state / "active.json").write_text(json.dumps({"generation": 1}), encoding="utf-8")
        (state / "routes.1.json").write_text(json.dumps(make_doc()), encoding="utf-8")
        (state / "routes.2.json").write_text(json.dumps(make_doc("model-b", generation=2)), encoding="utf-8")
        staging = state / "staging" / "fixture-stage"
        staging.mkdir(parents=True)
        (staging / "secure.json").write_text(json.dumps(secure), encoding="utf-8")
        (staging / "routes.2.json").write_text(json.dumps(make_doc("model-b", generation=2)), encoding="utf-8")
        identity = local / "LiteGateway" / "claude-runtime.json"
        args_c = [str(EXE), "claude", "--config", str(config), "--runtime-file", str(identity)]
        args_x = [str(EXE), "codex", "--state-dir", str(state), "--port", str(codex_port)]
        children = []

        def start(args):
            proc = subprocess.Popen(args, env=env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                                    creationflags=subprocess.CREATE_NO_WINDOW)
            children.append(proc)
            return proc

        try:
            codex = start(args_x)
            cbase, xbase = f"http://127.0.0.1:{claude_port}", f"http://127.0.0.1:{codex_port}"
            auth_x = {"Authorization": "Bearer " + LOCAL_TOKEN}
            control_x = {"Authorization": "Bearer " + CONTROL_TOKEN}
            with httpx.Client(trust_env=False, timeout=1.5) as client:
                assert wait_ready(client, codex, xbase + "/health", auth_x).status_code == 200
                assert client.get(xbase + "/v1/models", headers=auth_x).status_code == 200
                assert client.get(xbase + "/control/status", headers=control_x).json()["generation"] == 1
                assert client.post(xbase + "/control/preflight", headers=control_x,
                                   json={"generation": 2, "stagingId": "fixture-stage"}).json()["ok"]
                assert client.post(xbase + "/control/activate", headers=control_x, json={"generation": 2}).json()["ok"]
                assert client.get(xbase + "/control/status", headers=control_x).json()["generation"] == 2
                pipe = "\\\\.\\pipe\\" + get_control_pipe_name(state, codex_port)
                with open(pipe, "r+b", buffering=0) as connection:
                    connection.write(b'{"op":"handshake","nonce":"fixture"}\n')
                    handshake = json.loads(connection.readline())
                assert handshake["ok"] and handshake["pid"] == codex.pid and handshake["nonce"] == "fixture"
                print("PASS: packaged Codex health/models, preflight/activate and pipe handshake", flush=True)
                claude = start(args_c)
                assert wait_ready(client, claude, cbase + "/health/readiness").json()["available"] == 3
                assert client.get(cbase + "/v1/models", headers={"x-api-key": "test-local-master"}).status_code == 200
                identity_text = identity.read_text(encoding="utf-8")
                identity_doc = json.loads(identity_text)
                assert identity_doc["pid"] == claude.pid and identity_doc["instanceId"]
                control_token = unprotect_text(identity_doc["controlTokenDpapi"])
                assert control_token and control_token not in identity_text and control_token != "test-local-master"
                control_c = {"Authorization": "Bearer " + control_token}
                assert client.get(cbase + "/control/status", headers={"Authorization": "Bearer test-local-master"}).status_code == 401
                assert client.get(cbase + "/control/status", headers=control_c).json()["generation"] == 1
                listing = bridge("list", {})
                bridge("save_model", {"version": listing["version"], "alias": "claude-live",
                       "upstream_model": "live", "api_base": "https://live.example.test",
                       "timeout_seconds": "30", "api_key": "fixture-live"})
                reloaded = client.post(cbase + "/control/reload", headers=control_c)
                assert reloaded.status_code == 200 and reloaded.json()["generation"] == 2
                assert reloaded.json()["instanceId"] == identity_doc["instanceId"]
                assert claude.poll() is None and json.loads(identity.read_text(encoding="utf-8"))["pid"] == claude.pid
                assert client.get(cbase + "/health/readiness").json()["available"] == 4
                names = {item["id"] for item in client.get(cbase + "/v1/models",
                         headers={"x-api-key": "test-local-master"}).json()["data"]}
                assert "claude-live" in names
                duplicate = subprocess.run(args_c, env=env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                                           creationflags=subprocess.CREATE_NO_WINDOW, timeout=30)
                assert duplicate.returncode == 0
                assert claude.poll() is None
                assert json.loads(identity.read_text(encoding="utf-8"))["pid"] == claude.pid
                assert client.get(cbase + "/health/readiness").status_code == 200
                shutdown = client.post(cbase + "/control/shutdown", headers=control_c)
                assert shutdown.status_code == 200 and shutdown.json()["stopping"]
                assert claude.wait(timeout=15) == 0
                assert not identity.exists()
                with socket.socket() as probe:
                    probe.bind(("127.0.0.1", claude_port))
                assert client.get(xbase + "/health", headers=auth_x).status_code == 200
                claude = start(args_c)
                assert wait_ready(client, claude, cbase + "/health/readiness").json()["available"] == 4
                codex.terminate(); codex.wait(timeout=10)
                assert client.get(cbase + "/health/readiness").status_code == 200
            print("PASS: packaged dual-process control reload, graceful shutdown, same-port exclusion and independent operation")
        finally:
            for proc in reversed(children):
                if proc.poll() is None:
                    proc.terminate()
                    proc.wait(timeout=10)


if __name__ == "__main__":
    run()
