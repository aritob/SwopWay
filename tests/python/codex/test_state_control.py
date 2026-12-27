"""Tests for production gateway state store and control channel.

All tokens and credentials are synthetic test values; no real config,
auth.json, credentials, or external network are used.
"""

from __future__ import annotations

import asyncio
import json
import os
import socket
import subprocess
import sys
import tempfile
import time
import unittest
from pathlib import Path

import httpx
import uvicorn

ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__)))))
SRC = os.path.join(ROOT, "src")
if SRC not in sys.path:
    sys.path.insert(0, SRC)

from gateway.codex import VERSION  # noqa: E402
from gateway.codex.app import create_app  # noqa: E402
from gateway.codex.credentials import protect_text  # noqa: E402
from gateway.codex.routing import RouteConfigError, snapshot_from_dict  # noqa: E402
from gateway.codex.state import (  # noqa: E402
    ControlPipeServer,
    GatewayState,
    GatewayStateError,
    get_control_pipe_name,
    get_current_user_sid,
)

LOCAL_TOKEN = "local-state-test-token-123456"
CONTROL_TOKEN = "control-state-test-token-654321"
UPSTREAM_TOKEN = "dummy-upstream-secret-value-xyz"
HOST = "127.0.0.1:4200"


def make_doc(model="model-a", generation=1, ready=True, route_model=None):
    route_model = route_model or model
    return {
        "instanceId": "state-test-instance",
        "version": VERSION,
        "generation": generation,
        "ready": ready,
        "routes": [
            {
                "slug": route_model,
                "providerId": "provider-a",
                "upstreamModel": route_model,
                "baseUrl": "https://a.example.test/v1",
                "credentialRef": "provider-a",
                "available": True,
                "supportedReasoningEfforts": ["low", "high"],
                "defaultReasoningEffort": "low",
            }
        ],
    }


def make_secure_doc(base_url="https://a.example.test/v1"):
    return {
        "version": 1,
        "protected": True,
        "localToken": protect_text(LOCAL_TOKEN),
        "controlToken": protect_text(CONTROL_TOKEN),
        "credentials": {
            "provider-a": {
                "baseUrl": base_url,
                "protected": True,
                "token": protect_text(UPSTREAM_TOKEN),
            }
        },
    }


class GatewayStateTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.dir = Path(self.tmp.name)
        self.state = GatewayState(self.dir, port=4200)

    def tearDown(self):
        self.tmp.cleanup()

    def _write(self, name, doc):
        (self.dir / name).write_text(json.dumps(doc), encoding="utf-8")

    def _write_state(self, secure=None, active=None, routes=None):
        self._write("secure.json", secure if secure is not None else make_secure_doc())
        self._write("active.json", active if active is not None else {"generation": 1})
        self._write("routes.1.json", routes if routes is not None else make_doc())

    def test_load_active_decrypts_secure_and_routes(self):
        self._write_state()
        snap, local, control = self.state.load_active()
        self.assertEqual(local, LOCAL_TOKEN)
        self.assertEqual(control, CONTROL_TOKEN)
        self.assertEqual(snap.generation, 1)
        route = snap.resolve("model-a")
        self.assertIsNotNone(route)
        self.assertEqual(snap.credential_for(route), UPSTREAM_TOKEN)
        self.assertNotIn(UPSTREAM_TOKEN, (self.dir / "routes.1.json").read_text(encoding="utf-8"))

    def test_base_url_mismatch_marks_route_unavailable_without_credential(self):
        self._write_state(secure=make_secure_doc("https://wrong.example.test/v1"))
        snap = self.state.load_generation(1)
        route = snap.resolve("model-a")
        self.assertIsNotNone(route)
        self.assertFalse(route.available)
        self.assertIsNone(snap.credential_for(route) if route.available else None)

    def test_protected_flag_and_missing_secure_rejected(self):
        self._write_state(secure={**make_secure_doc(), "protected": False})
        with self.assertRaises(GatewayStateError):
            self.state.load_secure()
        (self.dir / "secure.json").unlink()
        with self.assertRaises(GatewayStateError):
            self.state.load_active()

    def test_generation_mismatch_and_not_ready_rejected(self):
        self._write_state(routes=make_doc(generation=2))
        with self.assertRaises(GatewayStateError):
            self.state.load_generation(1)
        self._write_state(routes=make_doc(ready=False))
        with self.assertRaises(GatewayStateError):
            self.state.load_generation(1)

    def test_runtime_write_shape_and_remove(self):
        self.state.write_runtime("inst-1", 3)
        doc = json.loads((self.dir / "runtime.json").read_text(encoding="utf-8"))
        self.assertEqual(doc["instanceId"], "inst-1")
        self.assertEqual(doc["generation"], 3)
        self.assertTrue(doc["ready"])
        self.assertEqual(doc["pid"], os.getpid())
        self.assertEqual(doc["pipeName"], get_control_pipe_name(self.dir, 4200))
        self.assertTrue(bool(doc["exePath"]))
        self.assertNotIn(LOCAL_TOKEN, json.dumps(doc))
        self.state.remove_runtime()
        self.assertFalse((self.dir / "runtime.json").exists())

    def test_staged_generation_and_control_pipe_handshake(self):
        stage_dir = self.dir / "staging" / "op-123"
        stage_dir.mkdir(parents=True, exist_ok=True)
        (stage_dir / "secure.json").write_text(json.dumps(make_secure_doc()), encoding="utf-8")
        (stage_dir / "routes.5.json").write_text(json.dumps(make_doc("model-staged", generation=5)), encoding="utf-8")
        snap = self.state.load_staged_generation("op-123", 5)
        self.assertEqual(snap.generation, 5)
        self.assertIsNotNone(snap.resolve("model-staged"))
        with self.assertRaises(GatewayStateError):
            self.state.load_staged_generation("../escape", 5)

        if sys.platform != "win32":
            return
        pipe_srv = ControlPipeServer(
            self.dir,
            4200,
            lambda: {
                "version": VERSION,
                "instanceId": "pipe-inst",
                "generation": 5,
                "port": 4200,
                "ready": True,
                "preflight": False,
            },
        )
        pipe_srv.start()
        try:
            with open(pipe_srv.pipe_path, "r+b", buffering=0) as fh:
                fh.write(b'{"op":"handshake","nonce":"abc-123"}\n')
                fh.flush()
                line = fh.readline()
            resp = json.loads(line.decode("utf-8"))
            self.assertTrue(resp["ok"])
            self.assertEqual(resp["nonce"], "abc-123")
            self.assertEqual(resp["pid"], os.getpid())
            self.assertEqual(resp["userSid"], get_current_user_sid())
            self.assertEqual(resp["instanceId"], "pipe-inst")
            self.assertEqual(resp["generation"], 5)
        finally:
            pipe_srv.stop()


class ControlChannelTests(unittest.IsolatedAsyncioTestCase):
    async def asyncSetUp(self):
        self.calls = []
        self.slow_started = asyncio.Event()
        self.release_slow = asyncio.Event()
        self.reload_docs = {}
        self.snapshots = {
            1: snapshot_from_dict(make_doc("model-a", 1), credentials={"provider-a": UPSTREAM_TOKEN}),
            2: snapshot_from_dict(make_doc("model-b", 2), credentials={"provider-a": UPSTREAM_TOKEN}),
        }

        async def handler(request):
            self.calls.append(request)
            if request.url.path.endswith("/responses") and request.headers.get("x-test-slow"):
                self.slow_started.set()
                await self.release_slow.wait()
                return httpx.Response(200, json={"id": "resp-slow"})
            body = json.loads(request.content.decode("utf-8"))
            if body.get("stream"):
                async def gen():
                    yield b'data: {"type":"response.output_text.delta","delta":"hi"}\n\n'
                    await self.release_slow.wait()
                    yield b'data: {"type":"response.completed"}\n\n'
                return httpx.Response(200, content=gen(), headers={"content-type": "text/event-stream"})
            return httpx.Response(200, json={"id": "resp-ok"})

        upstream = httpx.AsyncClient(transport=httpx.MockTransport(handler))
        self.addAsyncCleanup(upstream.aclose)

        def reload_cb(generation):
            if generation not in self.snapshots:
                raise GatewayStateError("no such generation")
            return self.snapshots[generation]

        def preflight_cb(staging_id, generation):
            if staging_id != "stage-1" or generation != 2:
                raise GatewayStateError("no such staged generation")
            return self.snapshots[2]

        self.app = create_app(
            self.snapshots[1],
            LOCAL_TOKEN,
            port=4200,
            http_client=upstream,
            control_token=CONTROL_TOKEN,
            reload_callback=reload_cb,
            preflight_callback=preflight_cb,
            timeout=httpx.Timeout(connect=1.0, read=5.0, write=1.0, pool=1.0),
        )
        self.client = httpx.AsyncClient(
            transport=httpx.ASGITransport(app=self.app),
            base_url="http://127.0.0.1:4200",
            follow_redirects=False,
        )
        self.addAsyncCleanup(self.client.aclose)

    def ctrl_headers(self, token=CONTROL_TOKEN):
        return {"Authorization": "Bearer " + token, "Content-Type": "application/json", "Host": HOST}

    def local_headers(self, token=LOCAL_TOKEN):
        return {"Authorization": "Bearer " + token, "Content-Type": "application/json", "Host": HOST}

    async def test_control_auth_and_status(self):
        r = await self.client.get("/control/status", headers=self.local_headers())
        self.assertEqual(r.status_code, 401)
        r2 = await self.client.get("/control/status", headers=self.ctrl_headers("wrong"))
        self.assertEqual(r2.status_code, 401)
        ok = await self.client.get("/control/status", headers=self.ctrl_headers())
        self.assertEqual(ok.status_code, 200)
        body = ok.json()
        self.assertEqual(body["instanceId"], "state-test-instance")
        self.assertEqual(body["generation"], 1)
        self.assertFalse(body["preflight"])
        self.assertEqual(body["activeRequests"], 0)
        self.assertNotIn(CONTROL_TOKEN, ok.text)
        self.assertNotIn(LOCAL_TOKEN, ok.text)

    async def test_preflight_and_activate_swap_generation(self):
        pre = await self.client.post("/control/preflight", headers=self.ctrl_headers(), json={"generation": 2})
        self.assertEqual(pre.status_code, 200)
        self.assertTrue(pre.json()["ok"])
        pre_staged = await self.client.post(
            "/control/preflight",
            headers=self.ctrl_headers(),
            json={"generation": 2, "stagingId": "stage-1"},
        )
        self.assertEqual(pre_staged.status_code, 200)
        self.assertTrue(pre_staged.json()["ok"])
        self.assertEqual((await self.client.post("/control/preflight", headers=self.ctrl_headers(), json={"generation": 9})).status_code, 400)
        self.assertEqual((await self.client.post("/control/preflight", headers=self.ctrl_headers(), json={"generation": "2"})).status_code, 400)
        self.assertEqual(
            (await self.client.post("/control/activate", headers=self.ctrl_headers(), json={"generation": 2, "stagingId": "stage-1"})).status_code,
            400,
        )

        act = await self.client.post("/control/activate", headers=self.ctrl_headers(), json={"generation": 2})
        self.assertEqual(act.status_code, 200)
        status = (await self.client.get("/control/status", headers=self.ctrl_headers())).json()
        self.assertEqual(status["generation"], 2)
        models = (await self.client.get("/v1/models", headers=self.local_headers())).json()
        self.assertEqual([m["id"] for m in models["data"]], ["model-b"])

    async def test_freeze_blocks_requests_and_hides_model(self):
        fz = await self.client.post("/control/freeze", headers=self.ctrl_headers(), json={"slugs": ["model-a"], "frozen": True})
        self.assertEqual(fz.status_code, 200)
        self.assertEqual(fz.json()["frozenCount"], 1)
        models = (await self.client.get("/v1/models", headers=self.local_headers())).json()
        self.assertEqual(models["data"], [])
        r = await self.client.post("/v1/responses", headers=self.local_headers(), json={"model": "model-a", "input": "hi"})
        self.assertEqual(r.status_code, 503)
        self.assertEqual(r.json()["error"]["code"], "route_frozen")
        self.assertEqual(self.calls, [])
        unf = await self.client.post("/control/freeze", headers=self.ctrl_headers(), json={"slugs": ["model-a"], "frozen": False})
        self.assertEqual(unf.json()["frozenCount"], 0)
        ok = await self.client.post("/v1/responses", headers=self.local_headers(), json={"model": "model-a", "input": "hi"})
        self.assertEqual(ok.status_code, 200)

        # Freezing an affected route before activation blocks new requests;
        # activating the new generation atomically clears the freeze.
        self.snapshots[3] = snapshot_from_dict(make_doc("model-a", 3), credentials={"provider-a": UPSTREAM_TOKEN})
        fz2 = await self.client.post("/control/freeze", headers=self.ctrl_headers(), json={"slugs": ["model-a"], "frozen": True})
        self.assertEqual(fz2.status_code, 200)
        blocked = await self.client.post("/v1/responses", headers=self.local_headers(), json={"model": "model-a", "input": "hi"})
        self.assertEqual(blocked.status_code, 503)
        act3 = await self.client.post("/control/activate", headers=self.ctrl_headers(), json={"generation": 3})
        self.assertEqual(act3.status_code, 200)
        after_act = await self.client.post("/v1/responses", headers=self.local_headers(), json={"model": "model-a", "input": "hi"})
        self.assertEqual(after_act.status_code, 200)

    async def test_inflight_stream_keeps_old_snapshot_and_counts_active(self):
        async def run_stream():
            return await self.client.post(
                "/v1/responses",
                headers=self.local_headers(),
                json={"model": "model-a", "input": "hi", "stream": True},
            )

        task = asyncio.create_task(run_stream())
        await asyncio.sleep(0.05)
        # activate new generation while old stream is in flight
        act = await self.client.post("/control/activate", headers=self.ctrl_headers(), json={"generation": 2})
        self.assertEqual(act.status_code, 200)
        self.release_slow.set()
        resp = await task
        self.assertEqual(resp.status_code, 200)
        self.assertIn("response.completed", resp.text)
        self.assertEqual(len(self.calls), 1)
        self.assertEqual(str(self.calls[0].url), "https://a.example.test/v1/responses")
        status = (await self.client.get("/control/status", headers=self.ctrl_headers())).json()
        self.assertEqual(status["generation"], 2)
        self.assertEqual(status["activeRequests"], 0)

    async def test_freeze_blocks_new_requests_while_inflight_stream_finishes(self):
        async def run_stream():
            return await self.client.post(
                "/v1/responses",
                headers=self.local_headers(),
                json={"model": "model-a", "input": "hi", "stream": True},
            )

        task = asyncio.create_task(run_stream())
        await asyncio.sleep(0.05)
        fz = await self.client.post(
            "/control/freeze",
            headers=self.ctrl_headers(),
            json={"slugs": ["model-a"], "frozen": True},
        )
        self.assertEqual(fz.status_code, 200)
        blocked = await self.client.post(
            "/v1/responses",
            headers=self.local_headers(),
            json={"model": "model-a", "input": "new"},
        )
        self.assertEqual(blocked.status_code, 503)
        self.assertEqual(blocked.json()["error"]["code"], "route_frozen")
        self.release_slow.set()
        resp = await task
        self.assertEqual(resp.status_code, 200)
        self.assertIn("response.completed", resp.text)
        self.assertEqual(len(self.calls), 1)

    async def test_control_rejects_host_and_bad_json(self):
        r = await self.client.get("/control/status", headers={"Host": "evil.example", "Authorization": "Bearer " + CONTROL_TOKEN})
        self.assertEqual(r.status_code, 403)
        bad = await self.client.post("/control/preflight", headers=self.ctrl_headers(), content="{bad")
        self.assertEqual(bad.status_code, 400)


class PreflightLeaseTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.dir = Path(self.tmp.name)

    def tearDown(self):
        self.tmp.cleanup()

    def _free_port(self) -> int:
        with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as s:
            s.bind(("127.0.0.1", 0))
            return int(s.getsockname()[1])

    def _write_staged(self, staging_id: str, generation: int = 1):
        stage_dir = self.dir / "staging" / staging_id
        stage_dir.mkdir(parents=True, exist_ok=True)
        (stage_dir / "secure.json").write_text(json.dumps(make_secure_doc()), encoding="utf-8")
        (stage_dir / f"routes.{generation}.json").write_text(
            json.dumps(make_doc("model-a", generation=generation)), encoding="utf-8"
        )

    def _write_formal(self, generation: int = 2):
        (self.dir / "secure.json").write_text(json.dumps(make_secure_doc()), encoding="utf-8")
        (self.dir / "active.json").write_text(json.dumps({"generation": generation}), encoding="utf-8")
        (self.dir / f"routes.{generation}.json").write_text(
            json.dumps(make_doc("model-b", generation=generation)), encoding="utf-8"
        )

    def _wait_ready(self, port: int, proc: subprocess.Popen, timeout: float = 10.0,
                    client: httpx.Client | None = None) -> dict:
        deadline = time.monotonic() + timeout
        rt = self.dir / "runtime.json"
        owns_client = client is None
        if owns_client:
            client = httpx.Client(trust_env=False, timeout=1.0)
        try:
            while time.monotonic() < deadline:
                if proc.poll() is not None:
                    err = proc.stderr.read() if proc.stderr else ""
                    raise AssertionError(f"gateway exited early rc={proc.returncode}: {err}")
                if rt.exists():
                    try:
                        r = client.get(
                            f"http://127.0.0.1:{port}/control/status",
                            headers={"Host": f"127.0.0.1:{port}", "Authorization": "Bearer " + CONTROL_TOKEN},
                            timeout=1.0,
                        )
                        if r.status_code == 200:
                            return r.json()
                    except Exception:
                        pass
                time.sleep(0.05)
            raise AssertionError("gateway did not become ready in time")
        finally:
            if owns_client:
                client.close()

    def _spawn_gateway(self, port: int, extra_args: list[str]) -> subprocess.Popen:
        env = os.environ.copy()
        env["PYTHONPATH"] = SRC
        return subprocess.Popen(
            [sys.executable, "-m", "gateway", "codex", "--state-dir", str(self.dir), "--port", str(port), *extra_args],
            cwd=SRC,
            env=env,
            stdout=subprocess.DEVNULL,
            stderr=subprocess.PIPE,
            text=True,
        )

    def _close_proc(self, proc: subprocess.Popen | None) -> None:
        if proc is None:
            return
        try:
            if proc.poll() is None:
                proc.terminate()
                proc.wait(timeout=3)
        except Exception:
            pass
        for stream in (proc.stdin, proc.stdout, proc.stderr):
            if stream is not None:
                try:
                    stream.close()
                except Exception:
                    pass

    def _spawn_dummy_parent(self) -> tuple[subprocess.Popen, str]:
        env = os.environ.copy()
        env["PYTHONPATH"] = SRC
        code = (
            "import sys; from gateway.codex.state import get_process_start_ticks; "
            "print(get_process_start_ticks(), flush=True); sys.stdin.read()"
        )
        proc = subprocess.Popen(
            [sys.executable, "-c", code],
            cwd=SRC,
            env=env,
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
        )
        ticks = proc.stdout.readline().strip()
        return proc, ticks

    def test_preflight_bounded_ttl_expires_and_releases_port(self):
        if sys.platform != "win32":
            self.skipTest("Windows only")
        self._write_staged("ttl-1", 1)
        port = self._free_port()
        proc = self._spawn_gateway(port, ["--staging-id", "ttl-1", "--generation", "1", "--preflight-ttl", "0.6"])
        try:
            st = self._wait_ready(port, proc)
            self.assertTrue(st["preflight"])
            self.assertFalse(st["ready"])
            rc = proc.wait(timeout=5.0)
            self.assertEqual(rc, 0)
            self.assertFalse((self.dir / "runtime.json").exists())
            with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as s:
                s.bind(("127.0.0.1", port))
        finally:
            self._close_proc(proc)

    def test_preflight_parent_exit_stops_unactivated_gateway(self):
        if sys.platform != "win32":
            self.skipTest("Windows only")
        self._write_staged("par-1", 1)
        port = self._free_port()
        parent, ticks = self._spawn_dummy_parent()
        gw = None
        try:
            gw = self._spawn_gateway(
                port,
                [
                    "--staging-id", "par-1", "--generation", "1",
                    "--parent-pid", str(parent.pid),
                    "--parent-start-ticks", ticks,
                    "--preflight-ttl", "30.0",
                ],
            )
            self._wait_ready(port, gw)
            parent.stdin.close()
            parent.wait(timeout=5.0)
            rc = gw.wait(timeout=5.0)
            self.assertEqual(rc, 0)
            self.assertFalse((self.dir / "runtime.json").exists())
        finally:
            self._close_proc(parent)
            self._close_proc(gw)

    def test_preflight_activate_cancels_lease_and_survives_parent_exit(self):
        if sys.platform != "win32":
            self.skipTest("Windows only")
        self._write_staged("act-1", 1)
        self._write_formal(2)
        port = self._free_port()
        parent, ticks = self._spawn_dummy_parent()
        gw = None
        try:
            # Create the HTTP client before starting the short lease. TLS
            # setup can otherwise consume most of the 0.8-second test window.
            with httpx.Client(trust_env=False, timeout=2.0) as client:
                gw = self._spawn_gateway(
                    port,
                    [
                        "--staging-id", "act-1", "--generation", "1",
                        "--parent-pid", str(parent.pid),
                        "--parent-start-ticks", ticks,
                        "--preflight-ttl", "0.8",
                    ],
                )
                self._wait_ready(port, gw, client=client)
                hdrs = {"Host": f"127.0.0.1:{port}", "Authorization": "Bearer " + CONTROL_TOKEN}
                pre = client.post(f"http://127.0.0.1:{port}/control/preflight", headers=hdrs, json={"generation": 2})
                self.assertEqual(pre.status_code, 200)
                act = client.post(f"http://127.0.0.1:{port}/control/activate", headers=hdrs, json={"generation": 2})
                self.assertEqual(act.status_code, 200)
            parent.stdin.close()
            parent.wait(timeout=5.0)
            time.sleep(1.0)
            self.assertIsNone(gw.poll())
            with httpx.Client(trust_env=False, timeout=2.0) as client:
                st = client.get(f"http://127.0.0.1:{port}/control/status", headers=hdrs)
                self.assertEqual(st.status_code, 200)
                body = st.json()
                self.assertFalse(body["preflight"])
                self.assertTrue(body["ready"])
                self.assertEqual(body["generation"], 2)
                self.assertEqual(body["frozenCount"], 0)
        finally:
            self._close_proc(parent)
            self._close_proc(gw)


if __name__ == "__main__":
    unittest.main()
